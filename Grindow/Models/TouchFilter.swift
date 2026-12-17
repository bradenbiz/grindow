import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Wraps `NSTouch.identity` (`any NSObjectProtocol & NSCopying`) using Objective-C
/// value equality (`isEqual:`) and `hash`, never `String(describing:)` — because
/// AppKit allocates fresh identity wrapper objects per `NSEvent` whose pointer
/// description changes every frame while `isEqual:` / `hash` stay stable.
struct TouchIdentityKey: Hashable {
    private let value: any NSObjectProtocol & NSCopying

    init(_ identity: any NSObjectProtocol & NSCopying) {
        self.value = identity
    }

    static func == (lhs: TouchIdentityKey, rhs: TouchIdentityKey) -> Bool {
        lhs.value.isEqual(rhs.value)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(value.hash)
    }
}

/// Classification of an AppKit `NSTouch.Phase` bitmask.
enum TouchPhaseKind: Equatable {
    case touching(began: Bool)
    case lifted
    case ignored
}

#if canImport(AppKit)
extension TouchReport {
    /// Classifies an `NSTouch.Phase` bitmask. `NSTouch.Phase.touching` combines
    /// `[.began, .moved, .stationary]`, so membership MUST use intersection
    /// (`!phase.isDisjoint(with: .touching)`), never `.contains(.touching)`.
    static func classify(phase: NSTouch.Phase) -> TouchPhaseKind {
        if !phase.isDisjoint(with: [.ended, .cancelled]) {
            return .lifted
        }
        if !phase.isDisjoint(with: .touching) {
            return .touching(began: !phase.isDisjoint(with: .began))
        }
        return .ignored
    }
}
#endif

/// Axis of a macOS Dock-swipe event (`kCGEventGestureSwipeMotion`).
enum DockSwipeAxis: Equatable {
    case horizontal
    case vertical

    init(direction: SwipeDirection) {
        switch direction {
        case .left, .right: self = .horizontal
        case .up, .down: self = .vertical
        }
    }
}

/// One trackpad gesture frame as reported by AppKit (`NSEvent.allTouches()`).
struct TouchReport: Equatable {
    /// Active, non-resting, indirect contacts currently touching the trackpad.
    let touching: [TouchPoint]
    /// Number of contacts in `touching` whose phase includes `.began`.
    let beganCount: Int
    /// Whether any contact in this event had phase `.ended` or `.cancelled`.
    let lifted: Bool
}

/// A filtered touch frame ready for `ThreeFingerSwipeRecognizer`.
struct AcceptedTouches: Equatable {
    /// True when freshly landed fingers replaced an older touch whose lift was missed.
    let restart: Bool
    let touches: [TouchPoint]
}

/// Filters AppKit `NSEvent.allTouches()` artifacts before swipe recognition.
///
/// Adapted from Spaceman's `TouchFilter` (MIT, anomalyco/spaceman):
/// - Mid-swipe, macOS occasionally delivers empty or partial touch reports with
///   no `.ended`/`.cancelled` phase while fingers remain down. Treating those as
///   lifts resets tracking mid-swipe and drops gestures (or clears the 4-finger
///   latch). We hold short reports for `partialHoldSeconds` unless a lift was
///   actually reported.
/// - If a lift was genuinely missed, either a gap exceeding `staleSeconds` or a
///   fresh set of contacts (`beganCount == count` or all new IDs) cleanly
///   restarts the gesture instead of leaving the recognizer wedged.
struct TouchFilter {
    var staleSeconds: TimeInterval = 0.5
    var partialHoldSeconds: TimeInterval = 0.15

    private var lastCount: Int = 0
    private var lastIDs: Set<Int32> = []
    private var shortSince: TimeInterval?
    private var lastReportAt: TimeInterval?

    mutating func reset() {
        lastCount = 0
        lastIDs.removeAll(keepingCapacity: true)
        shortSince = nil
        lastReportAt = nil
    }

    func areAllNew(_ touching: [TouchPoint]) -> Bool {
        guard !touching.isEmpty, !lastIDs.isEmpty else { return false }
        return touching.allSatisfy { !lastIDs.contains($0.id) }
    }

    /// Returns the touches to act on, or `nil` when skipping a transient partial report.
    mutating func filter(_ report: TouchReport, at timestamp: TimeInterval) -> AcceptedTouches? {
        if let last = lastReportAt, timestamp < last || (timestamp - last) > staleSeconds {
            lastCount = 0
            lastIDs.removeAll(keepingCapacity: true)
            shortSince = nil
        }
        lastReportAt = timestamp

        let count = report.touching.count
        let wholeSet = count > 0 && count >= min(lastCount, ThreeFingerSwipeRecognizer.fingerCount)
        let allNew = areAllNew(report.touching)
        let restart = lastCount > 0 && wholeSet && (report.beganCount == count || allNew)

        if !(restart || report.lifted || count >= lastCount) {
            let since = shortSince ?? timestamp
            shortSince = since
            if (timestamp - since) < partialHoldSeconds {
                return nil
            }
        }

        lastCount = count
        lastIDs = Set(report.touching.map(\.id))
        shortSince = nil
        return AcceptedTouches(restart: restart, touches: report.touching)
    }
}

/// Pure, testable trackpad swipe pipeline combining `TouchFilter`,
/// `ThreeFingerSwipeRecognizer`, pointer-button/Three-Finger-Drag suppression,
/// and per-gesture Dock-swipe ownership coordination.
struct SwipeInputPipeline {
    enum Output: Equatable {
        case began
        /// Recognized swipe, plus whether macOS's native Dock-swipe on this axis
        /// already passed through to the system for this gesture.
        case swipe(SwipeDirection, nativeDockPassedThrough: Bool)
    }

    var staleSeconds: TimeInterval = 0.5

    private(set) var touchFilter = TouchFilter()
    private(set) var recognizer = ThreeFingerSwipeRecognizer()
    private(set) var isTouching = false
    private(set) var isPointerSuppressed = false
    private(set) var activeTouchCount = 0
    private(set) var lastTouchTimestamp: TimeInterval?
    /// Most recent frame accepted by `touchFilter` (`nil` when the last report was skipped as transient).
    private(set) var lastAccepted: AcceptedTouches?
    /// Timestamp of the last non-skipped touch frame accepted by `touchFilter`.
    private var lastAcceptedTouchTimestamp: TimeInterval?

    /// If a real Dock-swipe `.began` passed through to macOS for the current
    /// gesture (for example, it arrived before the gesture tap saw 3 fingers),
    /// record its axis and time so Grindow will not also navigate on the same swipe.
    private var passedThroughDock: (axis: DockSwipeAxis, at: TimeInterval)?

    /// Interactive tracking locks before the discrete recognizer fires.
    /// Both paths must honor an earlier native swipe on the same axis.
    func dockOwns(_ direction: SwipeDirection) -> Bool {
        passedThroughDock?.axis == DockSwipeAxis(direction: direction)
    }
    /// Axis already claimed by Grindow during the current still-touching 3-finger
    /// gesture (either because Dock-control `.began` was suppressed or because
    /// the recognizer fired first).
    private var claimedDockAxis: DockSwipeAxis?

    // A fast vertical drag can end as a two-finger scroll when fingers lift
    // unevenly. Keep the tail of that same stream out of the returning app.
    private enum ScrollGuard {
        case dragging, lifting, momentumOnly
    }
    private var scrollGuard: (stage: ScrollGuard, deadline: TimeInterval)?
    private let scrollTail: TimeInterval = 0.15

    /// The interactive overlay locks earlier than the discrete recognizer.
    mutating func claimVerticalDrag() {
        guard let lastTouchTimestamp, activeTouchCount == ThreeFingerSwipeRecognizer.fingerCount,
              !isPointerSuppressed, !hasExtraFingers, !dockOwns(.up) else { return }
        scrollGuard = (.dragging, lastTouchTimestamp + staleSeconds)
    }

    private mutating func releaseScroll() {
        scrollGuard = nil
    }

    private func guardedStage(at timestamp: TimeInterval) -> ScrollGuard? {
        guard let scrollGuard, let lastTouchTimestamp,
              timestamp >= lastTouchTimestamp, timestamp <= scrollGuard.deadline else { return nil }
        return scrollGuard.stage
    }

    // The first wheel samples can precede the touch frame that locks the
    // overlay. Only watch this gap while three eligible fingers are down.
    private func trackingThreeFingers(at timestamp: TimeInterval) -> Bool {
        guard recognizer.isTracking, claimedDockAxis != .horizontal, passedThroughDock == nil,
              let lastAcceptedTouchTimestamp else { return false }
        return timestamp >= lastAcceptedTouchTimestamp && timestamp <= lastAcceptedTouchTimestamp + scrollTail
    }

    func watchesScroll(at timestamp: TimeInterval) -> Bool {
        guardedStage(at: timestamp) != nil || trackingThreeFingers(at: timestamp)
    }

    mutating func shouldSuppressScroll(_ event: CGEvent, at timestamp: TimeInterval) -> Bool {
        guard event.type == .scrollWheel,
              event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
              event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
              !event.flags.contains(.maskControl) else { return false }

        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        guard phase != 0 || momentum != 0 else { return false }

        let began = phase == CGScrollPhase.began.rawValue
        let direct = began || phase == CGScrollPhase.changed.rawValue
        let dy = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        if momentum == 0, direct, trackingThreeFingers(at: timestamp) {
            let dx = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
            if abs(Double(dy)) > SwipeResponse.dominance * abs(Double(dx)) { return true }
        }

        // Only a claimed vertical swipe can guard a staggered lift or inertia.
        guard let stage = guardedStage(at: timestamp) else { return false }
        // macOS can send mayBegin *during* the old momentum stream. Only
        // actual direct scrolling establishes that the new gesture took over.
        let freshMovement = stage == .momentumOnly && direct
        if momentum == 0 && (freshMovement || (began && !isTouching)) {
            releaseScroll()
            return false
        }
        if stage != .dragging {
            if phase == CGScrollPhase.cancelled.rawValue {
                releaseScroll()
            } else if momentum == CGMomentumScrollPhase.end.rawValue {
                // A previous swipe's end can arrive beside the next swipe's
                // momentum start while fingers are still lifting. Keep the
                // existing deadline in that case, without extending it.
                if stage != .lifting || !isTouching { releaseScroll() }
            } else if momentum != 0 {
                // Inertia can last much longer than the gap between samples.
                scrollGuard?.deadline = timestamp + scrollTail
            }
        }
        // Keep zero-delta end/cancel events for apps that saw a scroll start
        // before the third finger landed. Leave purely horizontal input alone.
        return dy != 0
    }

    /// True if a 4+ finger gesture is currently latched (so macOS 4-finger
    /// Mission Control / App Exposé / Space swipes must pass through untouched).
    var hasExtraFingers: Bool { recognizer.gestureHadExtraFingers }

    /// Decides whether an incoming real Dock-swipe `.began` on `axis` at `timestamp`
    /// belongs to an active 3-finger Grindow gesture and should be suppressed.
    ///
    /// Always evaluates live finger state rather than trusting trackpad plist caches,
    /// because WindowServer can continue emitting native 3-finger Dock swipes until
    /// `activateSettings -u` runs (or if another domain disagrees). Guarantees single
    /// ownership across all event orderings:
    /// - Passes through 4+ finger gestures, pointer drags, lifted fingers (Magic Mouse),
    ///   and gestures while Mission Control / Exposé is already open.
    /// - When passed through while `!exposeActive`, records `passedThroughDock`
    ///   so a subsequent 3-finger `.swipe` from the same gesture will not double-switch.
    mutating func handleDockSwipeBegan(
        axis: DockSwipeAxis,
        at timestamp: TimeInterval,
        exposeActive: Bool
    ) -> Bool {
        if exposeActive {
            return false
        }

        let freshTouch: Bool
        if let last = lastTouchTimestamp, timestamp >= last, (timestamp - last) <= staleSeconds {
            freshTouch = true
        } else {
            freshTouch = false
        }

        // Only suppress when 3 trackpad fingers are actively down right now (never
        // after lift, so a Magic Mouse swipe moments later passes through untouched).
        let activelyThreeFingers = isTouching
            && freshTouch
            && !isPointerSuppressed
            && !hasExtraFingers
            && (activeTouchCount == ThreeFingerSwipeRecognizer.fingerCount || recognizer.isTracking || claimedDockAxis == axis)

        if activelyThreeFingers {
            claimedDockAxis = axis
            passedThroughDock = nil
            return true
        }

        // Not suppressed: macOS will handle this Dock swipe. Remember it briefly
        // so if 3-finger touch frames arrive right afterward for the same swipe,
        // Grindow knows macOS already owns it.
        passedThroughDock = (axis, timestamp)
        return false
    }

    mutating func reset() {
        touchFilter.reset()
        releaseScroll()
        recognizer.reset()
        isTouching = false
        isPointerSuppressed = false
        activeTouchCount = 0
        lastTouchTimestamp = nil
        lastAccepted = nil
        lastAcceptedTouchTimestamp = nil
        passedThroughDock = nil
        claimedDockAxis = nil
    }

    /// Suppresses the current touch sequence when a mouse button is pressed or
    /// dragged while fingers are down (including macOS Accessibility Three-Finger Drag).
    mutating func pointerPressed() {
        releaseScroll()
        if isTouching {
            isPointerSuppressed = true
            claimedDockAxis = nil
            recognizer.reset()
        }
    }

    /// Processes one AppKit touch report at `timestamp` and returns any
    /// recognized `.began` or `.swipe` events.
    mutating func process(
        _ report: TouchReport,
        at timestamp: TimeInterval,
        pointerButtonDown: Bool
    ) -> [Output] {
        let previousTouchAt = lastTouchTimestamp
        let previousAcceptedAt = lastAcceptedTouchTimestamp
        if let last = previousTouchAt, timestamp < last || (timestamp - last) > staleSeconds {
            releaseScroll()
            isPointerSuppressed = false
            isTouching = false
            activeTouchCount = 0
            claimedDockAxis = nil
            recognizer.reset()
        }

        if let passed = passedThroughDock,
           timestamp < passed.at || (timestamp - passed.at) > staleSeconds {
            passedThroughDock = nil
        }

        guard let accepted = touchFilter.filter(report, at: timestamp) else {
            // Keep stale timer fresh across skipped partial reports without
            // advancing `lastAcceptedTouchTimestamp`.
            lastTouchTimestamp = timestamp
            lastAccepted = nil
            return []
        }

        lastTouchTimestamp = timestamp
        lastAccepted = accepted
        lastAcceptedTouchTimestamp = timestamp
        var outputs: [Output] = []

        let allBegan = report.beganCount > 0 && report.beganCount == accepted.touches.count
        if pointerButtonDown || accepted.touches.count > ThreeFingerSwipeRecognizer.fingerCount {
            releaseScroll()
        } else if accepted.restart || allBegan || (!isTouching && !accepted.touches.isEmpty) {
            // Only a new set of contacts can start a fresh scroll. A finger
            // can briefly land again while the others are still lifting.
            if let guardState = scrollGuard {
                scrollGuard = (.momentumOnly, min(guardState.deadline, timestamp + scrollTail))
            }
        } else if scrollGuard?.stage == .dragging {
            scrollGuard = accepted.touches.count == ThreeFingerSwipeRecognizer.fingerCount
                ? (.dragging, timestamp + staleSeconds) : (.lifting, timestamp + scrollTail)
        }

        if accepted.restart {
            isPointerSuppressed = false
            isTouching = false
            activeTouchCount = 0
            claimedDockAxis = nil
            // Only clear a Dock pass-through marker if it predates the old
            // gesture's last accepted touch; a marker recorded after that
            // belongs to this incoming gesture (even if a skipped partial
            // report intervened).
            if let passed = passedThroughDock,
               let previous = previousAcceptedAt,
               passed.at <= previous {
                passedThroughDock = nil
            }
            _ = recognizer.process([])
        }

        if accepted.touches.isEmpty {
            isTouching = false
            isPointerSuppressed = false
            activeTouchCount = 0
            claimedDockAxis = nil
            passedThroughDock = nil
            _ = recognizer.process([])
            return outputs
        }

        isTouching = true
        activeTouchCount = accepted.touches.count

        if pointerButtonDown {
            isPointerSuppressed = true
            claimedDockAxis = nil
            recognizer.reset()
            return outputs
        }

        if isPointerSuppressed {
            return outputs
        }

        if let event = recognizer.process(accepted.touches) {
            switch event {
            case .began:
                outputs.append(.began)
            case .swipe(let direction):
                let axis = DockSwipeAxis(direction: direction)
                let passedThrough = dockOwns(direction)
                if !passedThrough {
                    claimedDockAxis = axis
                    if axis == .vertical { claimVerticalDrag() }
                }
                outputs.append(.swipe(direction, nativeDockPassedThrough: passedThrough))
            }
        }
        return outputs
    }
}

/// Eligibility and target Spaces for a live 1:1 horizontal Dock-swipe drag.
struct InteractiveHorizontalPlan: Equatable {
    let displayID: String
    /// Adjacent macOS Space ID to the left (`currentIndex - 1`) if it matches the left grid cell.
    let leftTargetSpaceID: UInt64?
    /// Adjacent macOS Space ID to the right (`currentIndex + 1`) if it matches the right grid cell.
    let rightTargetSpaceID: UInt64?
    let pointX: Double
    let pointY: Double
}

/// Outcome emitted when an interactive 1:1 horizontal drag finishes.
struct InteractiveHorizontalOutcome: Equatable {
    let displayID: String
    let committed: Bool
    let targetSpaceID: UInt64?
}

/// Both the native Dock stream and Grindow's slide use the same normalized travel.
enum SwipeResponse {
    static let lockDelta = 0.012
    static let dominance = 1.25
    static let gain = 2.2
    static let highlight = 0.12
    static let glideThreshold = 0.65
    static let glideTarget = 0.72
    static let glideDuration = 0.070

    static func commits(progress: Double, velocity: Double) -> Bool {
        abs(progress) >= 0.28 || (abs(progress) >= 0.06 && abs(velocity) >= 0.9
            && progress.sign == velocity.sign)
    }
}

/// Pure, testable state machine for 1:1 live horizontal finger-following.
///
/// Tracks accepted 3-finger frames, locks onto horizontal movement once travel
/// exceeds `lockDelta` with horizontal dominance, streams cumulative progress
/// (`-1...1`) directly to `strafe_post_dock_swipe_phase`, and guarantees every
/// `Began` is matched by either `Ended` (commit) or `Cancelled` (rubber-band back).
struct InteractiveHorizontalDrag {
    enum Action: Equatable {
        case began(progress: Double)
        case changed(progress: Double)
        case ended(progress: Double, velocity: Double, outcome: InteractiveHorizontalOutcome)
        case cancelled(progress: Double, outcome: InteractiveHorizontalOutcome)
    }

    var verticalDeclineDelta: Double = 0.030
    var verticalDeclineDominance: Double = 1.5
    private(set) var activePlan: InteractiveHorizontalPlan?
    var isActive: Bool { activePlan != nil }

    /// Space ID currently being dragged toward when progress exceeds a gentle
    /// preview threshold, or `nil` when back near the starting Space.
    var previewTargetSpaceID: UInt64? {
        guard let plan = activePlan else { return nil }
        if lastProgress >= SwipeResponse.highlight { return plan.rightTargetSpaceID }
        if lastProgress <= -SwipeResponse.highlight { return plan.leftTargetSpaceID }
        return nil
    }

    private var activeIDs: Set<Int32> = []
    private var startPositions: [Int32: (x: Float, y: Float)] = [:]
    private var declinedForGesture = false
    private var lastProgress: Double = 0
    private var lastTimestamp: TimeInterval?
    private var smoothedVelocity: Double = 0

    /// Processes an accepted frame of touching fingers.
    /// `queryPlan` is called at most once per gesture when horizontal movement locks.
    mutating func update(
        contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        queryPlan: (SwipeDirection) -> InteractiveHorizontalPlan?
    ) -> [Action] {
        guard contacts.count == ThreeFingerSwipeRecognizer.fingerCount else {
            return finishOnLift()
        }

        let ids = Set(contacts.map(\.id))
        if ids != activeIDs {
            var actions: [Action] = []
            if isActive {
                actions.append(contentsOf: abort())
            }
            activeIDs = ids
            startPositions = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, ($0.x, $0.y)) })
            declinedForGesture = false
            lastProgress = 0
            lastTimestamp = timestamp
            smoothedVelocity = 0
            return actions
        }

        var sumDX: Double = 0
        var sumDY: Double = 0
        for contact in contacts {
            guard let start = startPositions[contact.id] else { continue }
            sumDX += Double(contact.x - start.x)
            sumDY += Double(contact.y - start.y)
        }
        let avgDX = sumDX / Double(contacts.count)
        let avgDY = sumDY / Double(contacts.count)

        if let plan = activePlan {
            let signedDX = invertSwipes ? -avgDX : avgDX
            let clamped = clampProgress(signedDX * SwipeResponse.gain, plan: plan)
            if let prevT = lastTimestamp, timestamp > prevT {
                let dt = timestamp - prevT
                let instVel = (clamped - lastProgress) / dt
                smoothedVelocity = smoothedVelocity * 0.45 + instVel * 0.55
            }
            lastTimestamp = timestamp
            if abs(clamped - lastProgress) < 0.0005 {
                return []
            }
            lastProgress = clamped
            return [.changed(progress: clamped)]
        }

        guard !declinedForGesture else { return [] }

        let absDX = abs(avgDX)
        let absDY = abs(avgDY)
        if absDY >= verticalDeclineDelta && absDY > absDX * verticalDeclineDominance {
            // Vertical gesture: decline interactive horizontal drag for this gesture.
            declinedForGesture = true
            return []
        }

        guard absDX >= SwipeResponse.lockDelta && absDX >= absDY * SwipeResponse.dominance else {
            return []
        }

        let rawDirection: SwipeDirection = avgDX > 0 ? .right : .left
        let navigationDirection = invertSwipes ? rawDirection.reversed : rawDirection
        guard let plan = queryPlan(navigationDirection) else {
            declinedForGesture = true
            return []
        }

        let initialAllowed = (navigationDirection == .right && plan.rightTargetSpaceID != nil)
            || (navigationDirection == .left && plan.leftTargetSpaceID != nil)
        guard initialAllowed else {
            declinedForGesture = true
            return []
        }

        activePlan = plan
        let signedDX = invertSwipes ? -avgDX : avgDX
        let initialProgress = clampProgress(signedDX * SwipeResponse.gain, plan: plan)
        if let prevT = lastTimestamp, timestamp > prevT {
            smoothedVelocity = initialProgress / (timestamp - prevT)
        }
        lastProgress = initialProgress
        lastTimestamp = timestamp
        return [.began(progress: 0), .changed(progress: initialProgress)]
    }

    /// Clean finger lift: commits if travel or flick velocity crosses threshold, else rubber-bands back.
    mutating func finishOnLift() -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        let vel = smoothedVelocity
        resetAll()

        let shouldCommit = SwipeResponse.commits(progress: progress, velocity: vel)
        let targetID: UInt64? = progress > 0 ? plan.rightTargetSpaceID : (progress < 0 ? plan.leftTargetSpaceID : nil)
        if shouldCommit, let targetID {
            let sign: Double = progress > 0 ? 1 : -1
            // Gentle native-like release velocity (WindowServer snaps instantaneously
            // if velocity is ~180+; callers smoothly glide progress past 0.55 first
            // when lifting early so WindowServer always glides cleanly to 100%).
            let exitVelocity = sign * min(max(abs(vel) * 2.5, 3.0), 12.0)
            let outcome = InteractiveHorizontalOutcome(displayID: plan.displayID, committed: true, targetSpaceID: targetID)
            return [.ended(progress: progress, velocity: exitVelocity, outcome: outcome)]
        } else {
            let outcome = InteractiveHorizontalOutcome(displayID: plan.displayID, committed: false, targetSpaceID: nil)
            return [.cancelled(progress: progress, outcome: outcome)]
        }
    }

    /// Immediate cancellation (4th finger, click/drag, stale timeout, stop, or tap reset).
    mutating func abort() -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        resetAll()
        let outcome = InteractiveHorizontalOutcome(displayID: plan.displayID, committed: false, targetSpaceID: nil)
        return [.cancelled(progress: progress, outcome: outcome)]
    }

    private func clampProgress(_ raw: Double, plan: InteractiveHorizontalPlan) -> Double {
        let low = plan.leftTargetSpaceID != nil ? -1.0 : 0.0
        let high = plan.rightTargetSpaceID != nil ? 1.0 : 0.0
        return min(high, max(low, raw))
    }

    private mutating func resetTrackingOnly() {
        activeIDs.removeAll()
        startPositions.removeAll(keepingCapacity: true)
        declinedForGesture = false
        lastProgress = 0
        lastTimestamp = nil
        smoothedVelocity = 0
    }

    private mutating func resetAll() {
        activePlan = nil
        resetTrackingOnly()
    }
}

/// Plan for a 1:1 ScreenCaptureKit-backed interactive drag (vertical row switches,
/// non-adjacent multi-Space horizontal jumps, and vertical/horizontal edge rubber-banding).
struct InteractiveOverlayPlan: Equatable {
    let displayID: String
    let originSpaceID: UInt64
    let direction: SwipeDirection
    /// Target Space ID, or `nil` when dragging against a grid edge (rubber-band only).
    let targetSpaceID: UInt64?
    /// Signed adjacent-Space delta in macOS's strip (`> 0` right, `< 0` left, `0` at edge).
    let stripDelta: Int
    let pointX: Double
    let pointY: Double

    /// The Dock queues gestures from the previous release's destination
    /// before the active Space ID updates. Counting that step twice overshoots.
    var followsPendingSwitch = false
    var targetLabel = "Desktop"

    func initialDelta(liveDelta: Int?) -> Int? {
        guard let liveDelta else { return nil }
        return followsPendingSwitch ? stripDelta : liveDelta
    }
}

/// Pure, testable 1:1 finger-following + rubber-band state machine for vertical
/// row switches, multi-Space jumps, and grid edges.
struct InteractiveOverlayDrag {
    enum Action: Equatable {
        case began(plan: InteractiveOverlayPlan, progress: Double)
        case changed(progress: Double)
        case finished(plan: InteractiveOverlayPlan, progress: Double, committed: Bool)
    }

    var edgeRubberBandLimit: Double = 0.14

    private(set) var activePlan: InteractiveOverlayPlan?
    var isActive: Bool { activePlan != nil }

    var previewTargetSpaceID: UInt64? {
        guard let plan = activePlan, let target = plan.targetSpaceID, lastProgress >= SwipeResponse.highlight else {
            return nil
        }
        return target
    }

    private var activeIDs: Set<Int32> = []
    private var startPositions: [Int32: (x: Float, y: Float)] = [:]
    private var declinedForGesture = false
    private var lastProgress: Double = 0
    private var lastTimestamp: TimeInterval?
    private var smoothedVelocity: Double = 0

    mutating func update(
        contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        queryPlan: (SwipeDirection) -> InteractiveOverlayPlan?
    ) -> [Action] {
        guard contacts.count == ThreeFingerSwipeRecognizer.fingerCount else {
            return finishOnLift()
        }

        let ids = Set(contacts.map(\.id))
        if ids != activeIDs {
            var actions: [Action] = []
            if isActive {
                actions.append(contentsOf: abort())
            }
            activeIDs = ids
            startPositions = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, ($0.x, $0.y)) })
            declinedForGesture = false
            lastProgress = 0
            lastTimestamp = timestamp
            smoothedVelocity = 0
            return actions
        }

        var sumDX: Double = 0
        var sumDY: Double = 0
        for contact in contacts {
            guard let start = startPositions[contact.id] else { continue }
            sumDX += Double(contact.x - start.x)
            sumDY += Double(contact.y - start.y)
        }
        let avgDX = sumDX / Double(contacts.count)
        let avgDY = sumDY / Double(contacts.count)

        if let plan = activePlan {
            let progress = computeProgress(avgDX: avgDX, avgDY: avgDY, plan: plan, invertSwipes: invertSwipes)
            if let prevT = lastTimestamp, timestamp > prevT {
                let dt = timestamp - prevT
                let instVel = (progress - lastProgress) / dt
                smoothedVelocity = smoothedVelocity * 0.45 + instVel * 0.55
            }
            lastTimestamp = timestamp
            if abs(progress - lastProgress) < 0.0005 {
                return []
            }
            lastProgress = progress
            return [.changed(progress: progress)]
        }

        guard !declinedForGesture else { return [] }

        let absDX = abs(avgDX)
        let absDY = abs(avgDY)
        let rawDirection: SwipeDirection
        if absDY >= SwipeResponse.lockDelta && absDY >= absDX * SwipeResponse.dominance {
            rawDirection = avgDY > 0 ? .up : .down
        } else if absDX >= SwipeResponse.lockDelta && absDX >= absDY * SwipeResponse.dominance {
            rawDirection = avgDX > 0 ? .right : .left
        } else {
            return []
        }

        let navigationDirection = invertSwipes ? rawDirection.reversed : rawDirection
        guard let plan = queryPlan(navigationDirection) else {
            declinedForGesture = true
            return []
        }

        activePlan = plan
        let initialProgress = computeProgress(avgDX: avgDX, avgDY: avgDY, plan: plan, invertSwipes: invertSwipes)
        if let prevT = lastTimestamp, timestamp > prevT {
            smoothedVelocity = initialProgress / (timestamp - prevT)
        }
        lastProgress = initialProgress
        lastTimestamp = timestamp
        return [.began(plan: plan, progress: initialProgress)]
    }

    mutating func finishOnLift() -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        let vel = smoothedVelocity
        resetAll()

        let shouldCommit = plan.targetSpaceID != nil && SwipeResponse.commits(progress: progress, velocity: vel)
        return [.finished(plan: plan, progress: progress, committed: shouldCommit)]
    }

    mutating func abort() -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        resetAll()
        return [.finished(plan: plan, progress: progress, committed: false)]
    }

    private func computeProgress(
        avgDX: Double,
        avgDY: Double,
        plan: InteractiveOverlayPlan,
        invertSwipes: Bool
    ) -> Double {
        let signedDelta: Double
        switch plan.direction {
        case .down:
            signedDelta = invertSwipes ? avgDY : -avgDY
        case .up:
            signedDelta = invertSwipes ? -avgDY : avgDY
        case .right:
            signedDelta = invertSwipes ? -avgDX : avgDX
        case .left:
            signedDelta = invertSwipes ? avgDX : -avgDX
        }
        let raw = max(0.0, signedDelta * SwipeResponse.gain)
        if plan.targetSpaceID == nil {
            // Smooth Apple-style damped edge rubber-banding.
            return edgeRubberBandLimit * (1.0 - exp(-raw / edgeRubberBandLimit))
        }
        return min(1.0, raw)
    }

    private mutating func resetTrackingOnly() {
        activeIDs.removeAll()
        startPositions.removeAll(keepingCapacity: true)
        declinedForGesture = false
        lastProgress = 0
        lastTimestamp = nil
        smoothedVelocity = 0
    }

    private mutating func resetAll() {
        activePlan = nil
        resetTrackingOnly()
    }
}
