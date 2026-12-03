import Foundation
#if canImport(AppKit)
import AppKit
#endif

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
    /// Timestamp of the last non-skipped touch frame accepted by `touchFilter`.
    private var lastAcceptedTouchTimestamp: TimeInterval?

    /// If a real Dock-swipe `.began` passed through to macOS for the current
    /// gesture (for example, it arrived before the gesture tap saw 3 fingers),
    /// record its axis and time so Grindow will not also navigate on the same swipe.
    private var passedThroughDock: (axis: DockSwipeAxis, at: TimeInterval)?
    /// Axis already claimed by Grindow during the current still-touching 3-finger
    /// gesture (either because Dock-control `.began` was suppressed or because
    /// the recognizer fired first).
    private var claimedDockAxis: DockSwipeAxis?

    /// True if a 4+ finger gesture is currently latched (so macOS 4-finger
    /// Mission Control / App Exposé / Space swipes must pass through untouched).
    var hasExtraFingers: Bool { recognizer.gestureHadExtraFingers }

    /// Decides whether an incoming real Dock-swipe `.began` on `axis` at `timestamp`
    /// belongs to an active 3-finger Grindow gesture and should be suppressed.
    ///
    /// Guarantees single ownership across all event orderings:
    /// - Passes through 4+ finger gestures, pointer drags, lifted fingers (Magic Mouse),
    ///   and axes macOS does not claim via Dock swipes (`axisClaimedByMacOS == false`).
    /// - When passed through while `axisClaimedByMacOS`, records `passedThroughDock`
    ///   so a subsequent `.swipe` from the same gesture will not double-switch.
    mutating func handleDockSwipeBegan(
        axis: DockSwipeAxis,
        at timestamp: TimeInterval,
        axisClaimedByMacOS: Bool,
        exposeActive: Bool
    ) -> Bool {
        if exposeActive || !axisClaimedByMacOS {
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
        recognizer.reset()
        isTouching = false
        isPointerSuppressed = false
        activeTouchCount = 0
        lastTouchTimestamp = nil
        lastAcceptedTouchTimestamp = nil
        passedThroughDock = nil
        claimedDockAxis = nil
    }

    /// Suppresses the current touch sequence when a mouse button is pressed or
    /// dragged while fingers are down (including macOS Accessibility Three-Finger Drag).
    mutating func pointerPressed() {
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
            return []
        }

        lastTouchTimestamp = timestamp
        lastAcceptedTouchTimestamp = timestamp
        var outputs: [Output] = []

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
                let passedThrough = passedThroughDock?.axis == axis
                if !passedThrough {
                    claimedDockAxis = axis
                }
                outputs.append(.swipe(direction, nativeDockPassedThrough: passedThrough))
            }
        }
        return outputs
    }
}
