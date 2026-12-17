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
    /// Final positions of already-tracked contacts whose phase is `.ended` on this frame
    /// (excluding `.cancelled`), so staggered and 1-frame flicks preserve their final travel.
    let liftedContacts: [TouchPoint]
    /// Trackpad physical `width / height` ratio (`1.0` when unknown; ~`1.55` on MacBook).
    let aspectRatio: Double

    init(
        touching: [TouchPoint],
        beganCount: Int,
        lifted: Bool,
        liftedContacts: [TouchPoint] = [],
        aspectRatio: Double = 1.0
    ) {
        self.touching = touching
        self.beganCount = beganCount
        self.lifted = lifted
        self.liftedContacts = liftedContacts
        self.aspectRatio = aspectRatio
    }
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
    var partialHoldSeconds: TimeInterval = 0.06

    private var lastCount: Int = 0
    private var lastIDs: Set<Int32> = []
    private var shortSince: TimeInterval?
    private var lastReportAt: TimeInterval?
    private var liftingThreeFingers = false

    /// True when a transient short/empty non-lift report is currently being held.
    var isHoldingShortReport: Bool { shortSince != nil }

    mutating func reset() {
        lastCount = 0
        lastIDs.removeAll(keepingCapacity: true)
        shortSince = nil
        lastReportAt = nil
        liftingThreeFingers = false
    }

    func areAllNew(_ touching: [TouchPoint]) -> Bool {
        guard !touching.isEmpty, !lastIDs.isEmpty else { return false }
        return touching.allSatisfy { !lastIDs.contains($0.id) }
    }

    /// Returns the touches to act on, or `nil` when skipping a transient partial report.
    mutating func filter(_ report: TouchReport, at timestamp: TimeInterval) -> AcceptedTouches? {
        if let last = lastReportAt, timestamp < last || (timestamp - last) > staleSeconds {
            reset()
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

        // The first real lift finishes both kinds of drag. A fingertip can land
        // again while the others roll off. Don't start another swipe from that
        // same hand, or block a fresh set of fingers with a time-based cooldown.
        let fingers = ThreeFingerSwipeRecognizer.fingerCount
        if count == 0 || restart || allNew || count > fingers {
            liftingThreeFingers = false
        } else if report.lifted && lastCount == fingers && count < fingers {
            liftingThreeFingers = true
        } else if liftingThreeFingers && count == fingers {
            shortSince = nil
            return nil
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
    private var verticalDrag = false
    private var scrollDeadline: TimeInterval?
    private let scrollTail: TimeInterval = 0.15

    /// The interactive overlay locks earlier than the discrete recognizer.
    mutating func claimVerticalDrag() {
        guard let lastTouchTimestamp, activeTouchCount == ThreeFingerSwipeRecognizer.fingerCount,
              !isPointerSuppressed, !hasExtraFingers, !dockOwns(.up) else { return }
        verticalDrag = true
        scrollDeadline = lastTouchTimestamp + staleSeconds
    }

    private mutating func releaseScroll() {
        verticalDrag = false
        scrollDeadline = nil
    }

    func watchesScroll(at timestamp: TimeInterval) -> Bool {
        guard let scrollDeadline, let lastTouchTimestamp else { return false }
        return timestamp >= lastTouchTimestamp && timestamp <= scrollDeadline
    }

    mutating func shouldSuppressScroll(_ event: CGEvent, at timestamp: TimeInterval) -> Bool {
        guard watchesScroll(at: timestamp),
              event.type == .scrollWheel,
              event.getIntegerValueField(.eventSourceUnixProcessID) == 0,
              event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0,
              !event.flags.contains(.maskControl) else { return false }

        let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
        let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
        guard phase != 0 || momentum != 0 else { return false }

        // A new scroll can arrive before its touch report. Always let it
        // start immediately after a full lift, even inside the tail window.
        if !isTouching && (phase == CGScrollPhase.began.rawValue || phase == CGScrollPhase.mayBegin.rawValue) {
            releaseScroll()
            return false
        }
        if !verticalDrag {
            if momentum == CGMomentumScrollPhase.end.rawValue || phase == CGScrollPhase.cancelled.rawValue {
                releaseScroll()
            } else if momentum != 0 {
                // Inertia can last much longer than the gap between samples.
                scrollDeadline = timestamp + scrollTail
            }
        }
        // Keep zero-delta end/cancel events for apps that saw a scroll start
        // before the third finger landed. Leave purely horizontal input alone.
        return event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) != 0
    }

    /// True if a 4+ finger gesture is currently latched (so macOS 4-finger
    /// Mission Control / App Exposé / Space swipes must pass through untouched).
    var hasExtraFingers: Bool { recognizer.gestureHadExtraFingers }

    /// True while `touchFilter` is briefly holding a short/empty non-lift report.
    var isHoldingShortReport: Bool { touchFilter.isHoldingShortReport }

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

        if pointerButtonDown || accepted.restart || report.beganCount > 0
            || accepted.touches.count > ThreeFingerSwipeRecognizer.fingerCount {
            releaseScroll()
        } else if verticalDrag {
            verticalDrag = accepted.touches.count == ThreeFingerSwipeRecognizer.fingerCount
            scrollDeadline = timestamp + (verticalDrag ? staleSeconds : scrollTail)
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

        if let event = recognizer.process(accepted.touches, xAspectRatio: Float(report.aspectRatio)) {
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

/// Result of querying whether an interactive drag can start for a direction.
enum DragPlanQuery<Plan> {
    case ready(Plan)
    /// Another Space transition is finishing confirmation (~10–40ms); retry on the
    /// next touch frame instead of permanently declining this gesture.
    case busy
    case unavailable
}

/// Sliding-window velocity and pullback tracker shared by both horizontal and
/// overlay drags. Immune to duplicate/stationary frames and fingertip roll-off
/// right before lift, while still honoring deliberate reversals and pauses.
struct SwipeVelocityTracker: Equatable {
    struct Sample: Equatable {
        let time: TimeInterval
        let progress: Double
    }

    private var samples: [Sample] = []
    private(set) var peakSignedProgress: Double = 0
    private(set) var peakForwardVelocity: Double = 0
    private(set) var peakForwardVelocityTime: TimeInterval?

    private let windowSeconds: TimeInterval = 0.065
    private let recentPeakSeconds: TimeInterval = 0.085

    mutating func reset() {
        samples.removeAll(keepingCapacity: true)
        peakSignedProgress = 0
        peakForwardVelocity = 0
        peakForwardVelocityTime = nil
    }

    mutating func record(progress: Double, at timestamp: TimeInterval) {
        if let last = samples.last {
            if timestamp < last.time {
                reset()
            } else if abs(progress - last.progress) < 0.0002 {
                // Ignore duplicate/sub-pixel coalesced frames so they don't zero out
                // flick velocity; only record once fingers actually pause (>= 25ms).
                if (timestamp - last.time) >= 0.025 {
                    samples.append(Sample(time: timestamp, progress: progress))
                    trim(before: timestamp - windowSeconds)
                }
                return
            } else if (timestamp - last.time) < 0.002 {
                // Replace sub-2ms coalesced burst in place to avoid derivative spikes.
                samples[samples.count - 1] = Sample(time: timestamp, progress: progress)
                updatePeaks(progress: progress, at: timestamp)
                return
            }
        }

        samples.append(Sample(time: timestamp, progress: progress))
        trim(before: timestamp - windowSeconds)
        updatePeaks(progress: progress, at: timestamp)
    }

    private mutating func trim(before cutoff: TimeInterval) {
        while samples.count > 2, let first = samples.first, first.time < cutoff {
            samples.removeFirst()
        }
        if samples.count > 16 {
            samples.removeFirst(samples.count - 16)
        }
    }

    private mutating func updatePeaks(progress: Double, at timestamp: TimeInterval) {
        if progress == 0 {
            peakSignedProgress = 0
        } else if peakSignedProgress != 0 && peakSignedProgress.sign != progress.sign {
            // Crossed zero to the opposite side (bidirectional horizontal drag).
            peakSignedProgress = progress
            peakForwardVelocity = 0
            peakForwardVelocityTime = nil
        } else if abs(progress) > abs(peakSignedProgress) {
            peakSignedProgress = progress
        }

        let v = windowedVelocity()
        if progress != 0, v != 0, v.sign == progress.sign {
            if peakForwardVelocity != 0 && peakForwardVelocity.sign != v.sign {
                peakForwardVelocity = 0
                peakForwardVelocityTime = nil
            }
            if abs(v) >= abs(peakForwardVelocity)
                || (peakForwardVelocityTime.map { timestamp - $0 > recentPeakSeconds } ?? true) {
                peakForwardVelocity = v
                peakForwardVelocityTime = timestamp
            }
        }
    }

    /// Velocity over the recent sliding window (`progress / second`).
    func windowedVelocity() -> Double {
        guard let latest = samples.last, samples.count >= 2 else { return 0 }
        for sample in samples {
            let dt = latest.time - sample.time
            if dt >= 0.004 {
                return (latest.progress - sample.progress) / dt
            }
        }
        let first = samples[0]
        let dt = latest.time - first.time
        return dt > 0 ? (latest.progress - first.progress) / dt : 0
    }

    /// Evaluates release velocity and whether the user deliberately pulled back toward 0.
    func evaluateRelease(progress: Double, at liftTime: TimeInterval?) -> (velocity: Double, pulledBack: Bool) {
        guard progress != 0 else { return (0, false) }
        let sign: Double = progress > 0 ? 1 : -1
        let now = liftTime ?? samples.last?.time ?? 0
        let winVel = windowedVelocity()
        let signedWinVel = winVel * sign

        let sameSidePeak = (peakSignedProgress * sign > 0) ? abs(peakSignedProgress) : abs(progress)
        let pullback = max(0, sameSidePeak - abs(progress))

        let activelyReversing = signedWinVel <= -0.45
        let draggedBack = pullback >= 0.055 && signedWinVel <= 0.15
        if activelyReversing || draggedBack {
            return (winVel, true)
        }

        // If the user held still for >= 90ms after moving, don't carry an old flick velocity.
        let idleBeforeLift = samples.last.map { max(0, now - $0.time) } ?? 0
        if idleBeforeLift >= 0.090 {
            return (0, false)
        }

        // Preserve fresh peak forward flick velocity across natural 1-2 frame lift roll-off.
        if let peakTime = peakForwardVelocityTime,
           (now - peakTime) <= recentPeakSeconds,
           peakForwardVelocity.sign == progress.sign,
           abs(peakForwardVelocity) > abs(winVel) {
            return (peakForwardVelocity, false)
        }
        return (winVel, false)
    }
}

/// Both the native Dock stream and Grindow's slide use the same isotropic travel.
enum SwipeResponse {
    static let lockDelta = 0.010
    static let dominance = 1.25
    static let gain = 2.6
    static let highlight = 0.10
    static let glideThreshold = 0.56
    static let glideTarget = 0.65
    static let defaultEdgeDistance = 0.055

    static func glideVelocity(speed: TransitionSpeed, rate: Double, release: Double = 0) -> Double {
        let base = max(abs(release), speed == .quick ? 36.0 : 28.0)
        return base * rate
    }

    static func commits(progress: Double, velocity: Double, pulledBack: Bool = false) -> Bool {
        let dist = abs(progress)
        guard dist > 0 else { return false }
        if pulledBack {
            return dist >= 0.45 && (velocity * (progress > 0 ? 1 : -1)) > -1.2
        }
        if dist >= 0.20 {
            return true
        }
        // Allow a gentler flick after clear travel, keeping the stricter
        // velocity floor for short movements near the initial lock.
        let minimumVelocity = dist >= 0.09 ? 0.70 : 0.75
        return dist >= 0.035 && abs(velocity) >= minimumVelocity && progress.sign == velocity.sign
    }

    /// Adjust the preset after accounting for finger speed and remaining travel.
    static func commitSlideDuration(remaining: Double, velocity: Double, speed: TransitionSpeed, rate: Double = 1) -> TimeInterval {
        let clampedRemaining = max(0.05, min(1.0, remaining))
        let base: TimeInterval = (speed == .smooth) ? 0.145 : 0.092
        let minDur: TimeInterval = (speed == .smooth) ? 0.072 : 0.052
        let maxDur: TimeInterval = (speed == .smooth) ? 0.155 : 0.100
        let speedFactor = 1.0 / (1.0 + max(0.0, abs(velocity) - 1.0) * 0.14)
        return max(minDur, min(maxDur, base * sqrt(clampedRemaining) * speedFactor)) / rate
    }

    /// Filters touching + ended contacts to already-tracked fingers with sane deltas
    /// so staggered lifts and 1-frame flicks never discard the final motion frame.
    static func trackedLiftContacts(
        touching: [TouchPoint],
        lifted: [TouchPoint],
        startPositions: [Int32: (x: Float, y: Float)],
        lastPositions: [Int32: (x: Float, y: Float)]
    ) -> [TouchPoint] {
        var result: [TouchPoint] = []
        var seen = Set<Int32>()
        for contact in touching where startPositions[contact.id] != nil {
            if seen.insert(contact.id).inserted {
                result.append(contact)
            }
        }
        for contact in lifted where startPositions[contact.id] != nil {
            guard !seen.contains(contact.id),
                  contact.x.isFinite, contact.y.isFinite else { continue }
            let ref = lastPositions[contact.id] ?? startPositions[contact.id]!
            guard abs(contact.x - ref.x) <= 0.35, abs(contact.y - ref.y) <= 0.35 else { continue }
            seen.insert(contact.id)
            result.append(contact)
        }
        return result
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
    /// Most recent active plan, preserved across `finishOnLift()`/`abort()` so single-frame
    /// flicks that begin and end in one call still have the display coordinates for CGEventPost.
    private(set) var lastActivePlan: InteractiveHorizontalPlan?
    var isActive: Bool { activePlan != nil }

    /// Last evaluated lift telemetry for diagnostics.
    private(set) var lastLiftSummary: (progress: Double, velocity: Double, pulledBack: Bool) = (0, 0, false)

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
    private var lastPositions: [Int32: (x: Float, y: Float)] = [:]
    private var declinedForGesture = false
    private var lastProgress: Double = 0
    private var velocityTracker = SwipeVelocityTracker()

    /// Convenience overload for tests returning `InteractiveHorizontalPlan?`.
    mutating func update(
        contacts: [TouchPoint],
        liftedContacts: [TouchPoint] = [],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        aspectRatio: Double = 1.0,
        queryPlan: (SwipeDirection) -> InteractiveHorizontalPlan?
    ) -> [Action] {
        update(
            contacts: contacts,
            liftedContacts: liftedContacts,
            at: timestamp,
            invertSwipes: invertSwipes,
            aspectRatio: aspectRatio
        ) { direction in
            if let plan = queryPlan(direction) { return .ready(plan) }
            return .unavailable
        }
    }

    /// Processes an accepted frame of touching fingers.
    mutating func update(
        contacts: [TouchPoint],
        liftedContacts: [TouchPoint] = [],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        aspectRatio: Double = 1.0,
        queryAvailability: (SwipeDirection) -> DragPlanQuery<InteractiveHorizontalPlan>
    ) -> [Action] {
        let isoScale = max(1.0, aspectRatio)
        if contacts.count != ThreeFingerSwipeRecognizer.fingerCount {
            let trackedFinal = SwipeResponse.trackedLiftContacts(
                touching: contacts,
                lifted: liftedContacts,
                startPositions: startPositions,
                lastPositions: lastPositions
            )
            if isActive {
                var actions: [Action] = []
                if !trackedFinal.isEmpty {
                    actions.append(contentsOf: applyActiveFrame(trackedFinal, at: timestamp, invertSwipes: invertSwipes, isoScale: isoScale))
                }
                actions.append(contentsOf: finishOnLift(at: timestamp))
                return actions
            }
            if !declinedForGesture,
               trackedFinal.count == ThreeFingerSwipeRecognizer.fingerCount,
               Set(trackedFinal.map(\.id)) == activeIDs,
               !activeIDs.isEmpty {
                var actions = tryBeginDrag(
                    with: trackedFinal,
                    at: timestamp,
                    invertSwipes: invertSwipes,
                    isoScale: isoScale,
                    queryAvailability: queryAvailability
                )
                if isActive {
                    actions.append(contentsOf: finishOnLift(at: timestamp))
                    return actions
                }
            }
            return finishOnLift(at: timestamp)
        }

        let ids = Set(contacts.map(\.id))
        if ids != activeIDs {
            var actions: [Action] = []
            if isActive {
                actions.append(contentsOf: abort())
            }
            activeIDs = ids
            startPositions = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, ($0.x, $0.y)) })
            lastPositions = startPositions
            declinedForGesture = false
            lastProgress = 0
            velocityTracker.reset()
            velocityTracker.record(progress: 0, at: timestamp)
            return actions
        }

        if isActive {
            return applyActiveFrame(contacts, at: timestamp, invertSwipes: invertSwipes, isoScale: isoScale)
        }

        return tryBeginDrag(
            with: contacts,
            at: timestamp,
            invertSwipes: invertSwipes,
            isoScale: isoScale,
            queryAvailability: queryAvailability
        )
    }

    private mutating func averageDelta(for contacts: [TouchPoint], isoScale: Double) -> (isoDX: Double, avgDY: Double)? {
        var sumDX: Double = 0
        var sumDY: Double = 0
        var count: Double = 0
        for contact in contacts {
            guard let start = startPositions[contact.id] else { continue }
            sumDX += Double(contact.x - start.x)
            sumDY += Double(contact.y - start.y)
            lastPositions[contact.id] = (contact.x, contact.y)
            count += 1
        }
        guard count > 0 else { return nil }
        return ((sumDX / count) * isoScale, sumDY / count)
    }

    private mutating func applyActiveFrame(
        _ contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        isoScale: Double
    ) -> [Action] {
        guard let plan = activePlan, let delta = averageDelta(for: contacts, isoScale: isoScale) else {
            return []
        }
        let signedDX = invertSwipes ? -delta.isoDX : delta.isoDX
        let clamped = clampProgress(signedDX * SwipeResponse.gain, plan: plan)
        velocityTracker.record(progress: clamped, at: timestamp)
        if abs(clamped - lastProgress) < 0.0005 {
            return []
        }
        lastProgress = clamped
        return [.changed(progress: clamped)]
    }

    private mutating func tryBeginDrag(
        with contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        isoScale: Double,
        queryAvailability: (SwipeDirection) -> DragPlanQuery<InteractiveHorizontalPlan>
    ) -> [Action] {
        guard !declinedForGesture, let delta = averageDelta(for: contacts, isoScale: isoScale) else {
            return []
        }

        let absDX = abs(delta.isoDX)
        let absDY = abs(delta.avgDY)
        if absDY >= verticalDeclineDelta && absDY > absDX * verticalDeclineDominance {
            declinedForGesture = true
            return []
        }

        guard absDX >= SwipeResponse.lockDelta && absDX >= absDY * SwipeResponse.dominance else {
            return []
        }

        let rawDirection: SwipeDirection = delta.isoDX > 0 ? .right : .left
        let navigationDirection = invertSwipes ? rawDirection.reversed : rawDirection
        let plan: InteractiveHorizontalPlan
        switch queryAvailability(navigationDirection) {
        case .ready(let p):
            plan = p
        case .busy:
            // Previous switch is finishing confirmation (~10-40ms); retry on next frame.
            return []
        case .unavailable:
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
        lastActivePlan = plan
        let signedDX = invertSwipes ? -delta.isoDX : delta.isoDX
        let initialProgress = clampProgress(signedDX * SwipeResponse.gain, plan: plan)
        velocityTracker.record(progress: initialProgress, at: timestamp)
        lastProgress = initialProgress
        return [.began(progress: 0), .changed(progress: initialProgress)]
    }

    /// Clean finger lift: commits if travel or flick velocity crosses threshold, else rubber-bands back.
    mutating func finishOnLift(at timestamp: TimeInterval? = nil) -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        let release = velocityTracker.evaluateRelease(progress: progress, at: timestamp)
        lastLiftSummary = (progress, release.velocity, release.pulledBack)
        resetAll()

        let shouldCommit = SwipeResponse.commits(
            progress: progress,
            velocity: release.velocity,
            pulledBack: release.pulledBack
        )
        let targetID: UInt64? = progress > 0 ? plan.rightTargetSpaceID : (progress < 0 ? plan.leftTargetSpaceID : nil)
        if shouldCommit, let targetID {
            let sign: Double = progress > 0 ? 1 : -1
            // Crisp, native-like release velocity: WindowServer snaps instantaneously
            // above ~180, while 16..36 glides smoothly and never rebounds past glideThreshold.
            let exitVelocity = sign * min(max(abs(release.velocity) * 3.5, 16.0), 36.0)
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
        lastLiftSummary = (progress, 0, false)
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
        lastPositions.removeAll(keepingCapacity: true)
        declinedForGesture = false
        lastProgress = 0
        velocityTracker.reset()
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
        case finished(plan: InteractiveOverlayPlan, progress: Double, velocity: Double, committed: Bool)
    }

    var edgeRubberBandLimit = SwipeResponse.defaultEdgeDistance

    private(set) var activePlan: InteractiveOverlayPlan?
    var isActive: Bool { activePlan != nil }

    /// Last evaluated lift telemetry for diagnostics.
    private(set) var lastLiftSummary: (progress: Double, velocity: Double, pulledBack: Bool) = (0, 0, false)

    var previewTargetSpaceID: UInt64? {
        guard let plan = activePlan, let target = plan.targetSpaceID, lastProgress >= SwipeResponse.highlight else {
            return nil
        }
        return target
    }

    private var activeIDs: Set<Int32> = []
    private var startPositions: [Int32: (x: Float, y: Float)] = [:]
    private var lastPositions: [Int32: (x: Float, y: Float)] = [:]
    private var declinedForGesture = false
    private var lastProgress: Double = 0
    private var velocityTracker = SwipeVelocityTracker()

    /// Convenience overload for tests returning `InteractiveOverlayPlan?`.
    mutating func update(
        contacts: [TouchPoint],
        liftedContacts: [TouchPoint] = [],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        aspectRatio: Double = 1.0,
        queryPlan: (SwipeDirection) -> InteractiveOverlayPlan?
    ) -> [Action] {
        update(
            contacts: contacts,
            liftedContacts: liftedContacts,
            at: timestamp,
            invertSwipes: invertSwipes,
            aspectRatio: aspectRatio
        ) { direction in
            if let plan = queryPlan(direction) { return .ready(plan) }
            return .unavailable
        }
    }

    mutating func update(
        contacts: [TouchPoint],
        liftedContacts: [TouchPoint] = [],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        aspectRatio: Double = 1.0,
        queryAvailability: (SwipeDirection) -> DragPlanQuery<InteractiveOverlayPlan>
    ) -> [Action] {
        let isoScale = max(1.0, aspectRatio)
        if contacts.count != ThreeFingerSwipeRecognizer.fingerCount {
            let trackedFinal = SwipeResponse.trackedLiftContacts(
                touching: contacts,
                lifted: liftedContacts,
                startPositions: startPositions,
                lastPositions: lastPositions
            )
            if isActive {
                var actions: [Action] = []
                if !trackedFinal.isEmpty {
                    actions.append(contentsOf: applyActiveFrame(trackedFinal, at: timestamp, invertSwipes: invertSwipes, isoScale: isoScale))
                }
                actions.append(contentsOf: finishOnLift(at: timestamp))
                return actions
            }
            if !declinedForGesture,
               trackedFinal.count == ThreeFingerSwipeRecognizer.fingerCount,
               Set(trackedFinal.map(\.id)) == activeIDs,
               !activeIDs.isEmpty {
                var actions = tryBeginDrag(
                    with: trackedFinal,
                    at: timestamp,
                    invertSwipes: invertSwipes,
                    isoScale: isoScale,
                    queryAvailability: queryAvailability
                )
                if isActive {
                    // A lock first seen on the lift frame has never been on
                    // screen. Only a committed flick needs a transition.
                    let finish = finishOnLift(at: timestamp)
                    guard case .finished(_, _, _, true)? = finish.first else { return [] }
                    actions.append(contentsOf: finish)
                    return actions
                }
            }
            return finishOnLift(at: timestamp)
        }

        let ids = Set(contacts.map(\.id))
        if ids != activeIDs {
            var actions: [Action] = []
            if isActive {
                actions.append(contentsOf: abort())
            }
            activeIDs = ids
            startPositions = Dictionary(uniqueKeysWithValues: contacts.map { ($0.id, ($0.x, $0.y)) })
            lastPositions = startPositions
            declinedForGesture = false
            lastProgress = 0
            velocityTracker.reset()
            velocityTracker.record(progress: 0, at: timestamp)
            return actions
        }

        if isActive {
            return applyActiveFrame(contacts, at: timestamp, invertSwipes: invertSwipes, isoScale: isoScale)
        }

        return tryBeginDrag(
            with: contacts,
            at: timestamp,
            invertSwipes: invertSwipes,
            isoScale: isoScale,
            queryAvailability: queryAvailability
        )
    }

    private mutating func averageDelta(for contacts: [TouchPoint], isoScale: Double) -> (isoDX: Double, avgDY: Double)? {
        var sumDX: Double = 0
        var sumDY: Double = 0
        var count: Double = 0
        for contact in contacts {
            guard let start = startPositions[contact.id] else { continue }
            sumDX += Double(contact.x - start.x)
            sumDY += Double(contact.y - start.y)
            lastPositions[contact.id] = (contact.x, contact.y)
            count += 1
        }
        guard count > 0 else { return nil }
        return ((sumDX / count) * isoScale, sumDY / count)
    }

    private mutating func applyActiveFrame(
        _ contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        isoScale: Double
    ) -> [Action] {
        guard let plan = activePlan, let delta = averageDelta(for: contacts, isoScale: isoScale) else {
            return []
        }
        let progress = computeProgress(isoDX: delta.isoDX, avgDY: delta.avgDY, plan: plan, invertSwipes: invertSwipes)
        velocityTracker.record(progress: progress, at: timestamp)
        if abs(progress - lastProgress) < 0.0005 {
            return []
        }
        lastProgress = progress
        return [.changed(progress: progress)]
    }

    private mutating func tryBeginDrag(
        with contacts: [TouchPoint],
        at timestamp: TimeInterval,
        invertSwipes: Bool,
        isoScale: Double,
        queryAvailability: (SwipeDirection) -> DragPlanQuery<InteractiveOverlayPlan>
    ) -> [Action] {
        guard !declinedForGesture, let delta = averageDelta(for: contacts, isoScale: isoScale) else {
            return []
        }

        let absDX = abs(delta.isoDX)
        let absDY = abs(delta.avgDY)
        let rawDirection: SwipeDirection
        if absDY >= SwipeResponse.lockDelta && absDY >= absDX * SwipeResponse.dominance {
            rawDirection = delta.avgDY > 0 ? .up : .down
        } else if absDX >= SwipeResponse.lockDelta && absDX >= absDY * SwipeResponse.dominance {
            rawDirection = delta.isoDX > 0 ? .right : .left
        } else {
            return []
        }

        let navigationDirection = invertSwipes ? rawDirection.reversed : rawDirection
        let plan: InteractiveOverlayPlan
        switch queryAvailability(navigationDirection) {
        case .ready(let p):
            plan = p
        case .busy:
            return []
        case .unavailable:
            declinedForGesture = true
            return []
        }

        activePlan = plan
        let initialProgress = computeProgress(isoDX: delta.isoDX, avgDY: delta.avgDY, plan: plan, invertSwipes: invertSwipes)
        velocityTracker.record(progress: initialProgress, at: timestamp)
        lastProgress = initialProgress
        return [.began(plan: plan, progress: initialProgress)]
    }

    mutating func finishOnLift(at timestamp: TimeInterval? = nil) -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        let release = velocityTracker.evaluateRelease(progress: progress, at: timestamp)
        lastLiftSummary = (progress, release.velocity, release.pulledBack)
        resetAll()

        let shouldCommit = plan.targetSpaceID != nil
            && SwipeResponse.commits(progress: progress, velocity: release.velocity, pulledBack: release.pulledBack)
        return [.finished(plan: plan, progress: progress, velocity: release.velocity, committed: shouldCommit)]
    }

    mutating func abort() -> [Action] {
        guard let plan = activePlan else {
            resetTrackingOnly()
            return []
        }
        let progress = lastProgress
        lastLiftSummary = (progress, 0, false)
        resetAll()
        return [.finished(plan: plan, progress: progress, velocity: 0, committed: false)]
    }

    private func computeProgress(
        isoDX: Double,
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
            signedDelta = invertSwipes ? -isoDX : isoDX
        case .left:
            signedDelta = invertSwipes ? isoDX : -isoDX
        }
        if plan.targetSpaceID == nil {
            // Start at rest when the axis locks. Resist from the first
            // visible movement instead of applying the full swipe gain.
            let excess = max(0, signedDelta - SwipeResponse.lockDelta)
            return edgeRubberBandLimit * (1 - exp(-0.42 * excess / SwipeResponse.defaultEdgeDistance))
        }
        return min(1, max(0, signedDelta * SwipeResponse.gain))
    }

    private mutating func resetTrackingOnly() {
        activeIDs.removeAll()
        startPositions.removeAll(keepingCapacity: true)
        lastPositions.removeAll(keepingCapacity: true)
        declinedForGesture = false
        lastProgress = 0
        velocityTracker.reset()
    }

    private mutating func resetAll() {
        activePlan = nil
        resetTrackingOnly()
    }
}
