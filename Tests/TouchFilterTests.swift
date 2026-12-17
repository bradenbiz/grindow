import AppKit
import XCTest
@testable import GrindowCore

final class TouchFilterTests: XCTestCase {
    private let threeRest: [TouchPoint] = [
        TouchPoint(id: 1, x: 0.4, y: 0.5),
        TouchPoint(id: 2, x: 0.5, y: 0.5),
        TouchPoint(id: 3, x: 0.6, y: 0.5)
    ]

    private func moved(_ fingers: [TouchPoint], dx: Float = 0, dy: Float = 0) -> [TouchPoint] {
        fingers.map { TouchPoint(id: $0.id, x: $0.x + dx, y: $0.y + dy) }
    }

    func testTouchIdentityKeyMatchesDistinctObjCWrappersByValueEquality() {
        final class FakeTouchIdentity: NSObject, NSCopying {
            let slot: Int
            init(_ slot: Int) { self.slot = slot }
            override func isEqual(_ object: Any?) -> Bool {
                (object as? FakeTouchIdentity)?.slot == slot
            }
            override var hash: Int { slot.hashValue }
            func copy(with zone: NSZone? = nil) -> Any { FakeTouchIdentity(slot) }
        }

        // Distinct object instances with different pointer descriptions but equal `isEqual:` / `hash`
        // must map to the exact same StableTouchIDs across frames.
        let frame1 = [FakeTouchIdentity(1), FakeTouchIdentity(2), FakeTouchIdentity(3)]
        let frame2 = [FakeTouchIdentity(1), FakeTouchIdentity(2), FakeTouchIdentity(3)]
        XCTAssertNotEqual(String(describing: frame1[0]), String(describing: frame2[0]))

        var stable = StableTouchIDs<TouchIdentityKey>()
        let ids1 = stable.ids(for: frame1.map(TouchIdentityKey.init))
        let ids2 = stable.ids(for: frame2.map(TouchIdentityKey.init))
        XCTAssertEqual(ids1, ids2)
    }

    func testAppKitTouchPhaseClassificationUsesIntersectionNotSubset() {
        // NSTouch.Phase.touching is [.began, .moved, .stationary], so each single phase
        // must match via intersection (not .contains(.touching), which is always false).
        XCTAssertEqual(TouchReport.classify(phase: .began), .touching(began: true))
        XCTAssertEqual(TouchReport.classify(phase: .moved), .touching(began: false))
        XCTAssertEqual(TouchReport.classify(phase: .stationary), .touching(began: false))
        XCTAssertEqual(TouchReport.classify(phase: .ended), .lifted)
        XCTAssertEqual(TouchReport.classify(phase: .cancelled), .lifted)
        XCTAssertEqual(TouchReport.classify(phase: []), .ignored)
    }

    func testMidSwipeEmptyAndShortPartialReportsDoNotDropSwipe() {
        var pipeline = SwipeInputPipeline()

        // Three fingers land and start moving up.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.00, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.05), beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false),
            []
        )

        // macOS emits a transient empty report and a 2-finger partial report with no lift.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.04, pointerButtonDown: false),
            []
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: Array(moved(threeRest, dy: 0.06).prefix(2)), beganCount: 0, lifted: false), at: 1.06, pointerButtonDown: false),
            []
        )

        // Next full 3-finger frame reaches 0.09 total travel -> swipe still fires!
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.09), beganCount: 0, lifted: false), at: 1.08, pointerButtonDown: false),
            [.swipe(.up, nativeDockPassedThrough: false)]
        )
    }

    func testTransientEmptyFrameDoesNotResetStableTouchIDsMidSwipe() {
        var stable = StableTouchIDs<String>()
        var pipeline = SwipeInputPipeline()

        func feed(_ raw: [(String, Float, Float)], beganCount: Int = 0, lifted: Bool = false, at t: TimeInterval) -> [SwipeInputPipeline.Output] {
            let ids = stable.ids(for: raw.map(\.0), prune: lifted)
            let contacts = zip(ids, raw).map { TouchPoint(id: $0, x: $1.1, y: $1.2) }
            let out = pipeline.process(TouchReport(touching: contacts, beganCount: beganCount, lifted: lifted), at: t, pointerButtonDown: false)
            if !pipeline.isTouching { stable.reset() }
            return out
        }

        XCTAssertEqual(feed([("a", 0.4, 0.5), ("b", 0.5, 0.5), ("c", 0.6, 0.5)], beganCount: 3, at: 1.00), [.began])
        XCTAssertEqual(feed([("a", 0.45, 0.5), ("b", 0.55, 0.5), ("c", 0.65, 0.5)], at: 1.02), [])
        // Transient empty report (lifted == false) must NOT wipe StableTouchIDs.
        XCTAssertEqual(feed([], at: 1.04), [])
        // Continuing past 0.08 with the same identities fires the swipe instead of restarting.
        XCTAssertEqual(
            feed([("a", 0.50, 0.5), ("b", 0.60, 0.5), ("c", 0.70, 0.5)], at: 1.06),
            [.swipe(.right, nativeDockPassedThrough: false)]
        )
    }

    func testStaggeredLiftCannotStartAnotherDragWithTheSameFingers() {
        var pipeline = SwipeInputPipeline()
        func feed(_ contacts: [TouchPoint], began: Int = 0, lifted: Bool = false, at t: Double) -> [SwipeInputPipeline.Output] {
            pipeline.process(TouchReport(touching: contacts, beganCount: began, lifted: lifted),
                             at: t, pointerButtonDown: false)
        }
        let end = moved(threeRest, dx: -0.12)
        XCTAssertEqual(feed(threeRest, began: 3, at: 1), [.began])
        XCTAssertEqual(feed(end, at: 1.060), [.swipe(.left, nativeDockPassedThrough: false)])
        XCTAssertEqual(feed(Array(end.prefix(2)), lifted: true, at: 1.070), [])
        XCTAssertEqual(pipeline.lastAccepted?.touches.count, 2) // finish the first drag

        // One fingertip touches again as the other two roll off the pad.
        let tail = Array(end.prefix(2)) + [TouchPoint(id: 4, x: 0.48, y: 0.5)]
        XCTAssertEqual(feed(tail, began: 1, at: 1.078), [])
        XCTAssertNil(pipeline.lastAccepted, "The interactive path must not start a second drag")
        XCTAssertEqual(feed(moved(tail, dx: -0.10), at: 1.086), [])
        XCTAssertNil(pipeline.lastAccepted)

        // A genuinely new set of contacts can reverse immediately, even with a missed lift.
        let fresh = threeRest.map { TouchPoint(id: $0.id + 10, x: $0.x, y: $0.y) }
        XCTAssertEqual(feed(fresh, began: 3, at: 1.095), [.began])
        XCTAssertEqual(feed(moved(fresh, dx: 0.12), at: 1.120), [.swipe(.right, nativeDockPassedThrough: false)])
    }

    func testMidSwipePartialReportDoesNotClearFourFingerLatch() {
        var pipeline = SwipeInputPipeline()
        let four = threeRest + [TouchPoint(id: 4, x: 0.7, y: 0.5)]

        _ = pipeline.process(TouchReport(touching: four, beganCount: 4, lifted: false), at: 1.00, pointerButtonDown: false)
        XCTAssertTrue(pipeline.hasExtraFingers)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .vertical, at: 1.01, exposeActive: false))

        // Transient empty report must not clear the 4-finger latch.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false)
        XCTAssertTrue(pipeline.hasExtraFingers)

        // Uneven lift back to 3 fingers still stays latched and does not fire or suppress.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.2), beganCount: 0, lifted: true), at: 1.04, pointerButtonDown: false),
            []
        )
        XCTAssertTrue(pipeline.hasExtraFingers)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .vertical, at: 1.05, exposeActive: false))

        // Real lift clears the latch.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 1.10, pointerButtonDown: false)
        XCTAssertFalse(pipeline.hasExtraFingers)
    }

    func testSustainedEmptyReportEventuallyReleasesGesture() {
        var pipeline = SwipeInputPipeline()

        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.00, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.12), beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false),
            [.swipe(.up, nativeDockPassedThrough: false)]
        )

        // Empty reports with lifted=false are held for 0.15s, then accepted so the next gesture works.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.05, pointerButtonDown: false)
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.25, pointerButtonDown: false)
        XCTAssertFalse(pipeline.isTouching)

        let fresh = [
            TouchPoint(id: 10, x: 0.4, y: 0.5),
            TouchPoint(id: 11, x: 0.5, y: 0.5),
            TouchPoint(id: 12, x: 0.6, y: 0.5)
        ]
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: fresh, beganCount: 3, lifted: false), at: 1.30, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(fresh, dx: 0.12), beganCount: 0, lifted: false), at: 1.35, pointerButtonDown: false),
            [.swipe(.right, nativeDockPassedThrough: false)]
        )
    }

    func testFreshFingerSetRestartsAfterMissedLift() {
        var pipeline = SwipeInputPipeline()

        // First gesture completes, lift is never delivered.
        _ = pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.00, pointerButtonDown: false)
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.12), beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false),
            [.swipe(.up, nativeDockPassedThrough: false)]
        )

        // Immediately (within staleSeconds) three brand-new fingers land -> cleanly restarts!
        let nextFingers = [
            TouchPoint(id: 21, x: 0.4, y: 0.5),
            TouchPoint(id: 22, x: 0.5, y: 0.5),
            TouchPoint(id: 23, x: 0.6, y: 0.5)
        ]
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: nextFingers, beganCount: 3, lifted: false), at: 1.15, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(nextFingers, dy: -0.12), beganCount: 0, lifted: false), at: 1.20, pointerButtonDown: false),
            [.swipe(.down, nativeDockPassedThrough: false)]
        )
    }

    func testStaleGapResetsWedgedGestureAndFourFingerLatch() {
        var pipeline = SwipeInputPipeline()
        let four = threeRest + [TouchPoint(id: 4, x: 0.7, y: 0.5)]
        _ = pipeline.process(TouchReport(touching: four, beganCount: 4, lifted: false), at: 1.00, pointerButtonDown: false)
        XCTAssertTrue(pipeline.hasExtraFingers)

        // More than 0.5s later without any lift frame: stale gap resets cleanly.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.70, pointerButtonDown: false),
            [.began]
        )
        XCTAssertFalse(pipeline.hasExtraFingers)
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: -0.12), beganCount: 0, lifted: false), at: 1.75, pointerButtonDown: false),
            [.swipe(.left, nativeDockPassedThrough: false)]
        )
    }

    func testPointerDragSuppressesSwipeUntilLift() {
        var pipeline = SwipeInputPipeline()

        // Normal click before touching does not suppress the next swipe.
        pipeline.pointerPressed()
        XCTAssertFalse(pipeline.isPointerSuppressed)

        // Touching 3 fingers, then mouse button goes down (e.g. Three-Finger Drag) -> suppressed until lift.
        _ = pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.00, pointerButtonDown: false)
        pipeline.pointerPressed()
        XCTAssertTrue(pipeline.isPointerSuppressed)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.01, exposeActive: false))
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: 0.2), beganCount: 0, lifted: false), at: 1.05, pointerButtonDown: false),
            []
        )

        // Lifting all fingers re-arms swipes.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 1.10, pointerButtonDown: false)
        XCTAssertFalse(pipeline.isPointerSuppressed)
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.20, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: 0.12), beganCount: 0, lifted: false), at: 1.25, pointerButtonDown: false),
            [.swipe(.right, nativeDockPassedThrough: false)]
        )
    }

    func testDockSwipeOwnershipAcrossEventOrderingsAndMagicMouse() {
        var pipeline = SwipeInputPipeline()

        // 1. Magic Mouse swipe with no trackpad fingers down -> passes through.
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.00, exposeActive: false))

        // 2. If Dock's .began arrived BEFORE gesture tap saw 3 fingers (passed through),
        //    subsequent swipe on the same axis reports nativeDockPassedThrough = true (no double switch).
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.01, pointerButtonDown: false),
            [.began]
        )
        XCTAssertTrue(pipeline.dockOwns(.left))
        XCTAssertTrue(pipeline.dockOwns(.right))
        XCTAssertFalse(pipeline.dockOwns(.up))
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: 0.12), beganCount: 0, lifted: false), at: 1.03, pointerButtonDown: false),
            [.swipe(.right, nativeDockPassedThrough: true)]
        )
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 1.10, pointerButtonDown: false)

        // 3. Normal ordering (3 fingers down first, then Dock .began) -> suppressed, swipe owned by Grindow.
        _ = pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 2.00, pointerButtonDown: false)
        XCTAssertTrue(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 2.02, exposeActive: false))
        XCTAssertFalse(pipeline.dockOwns(.left))
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: -0.12), beganCount: 0, lifted: false), at: 2.04, pointerButtonDown: false),
            [.swipe(.left, nativeDockPassedThrough: false)]
        )

        // 4. After fingers lift, a Magic Mouse swipe 50 ms later MUST NOT be suppressed.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 2.10, pointerButtonDown: false)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 2.15, exposeActive: false))
    }

    func testDockPassThroughPreservedAcrossMissedLiftFreshFingerRestart() {
        var pipeline = SwipeInputPipeline()

        // Previous gesture had 4 fingers (so Dock won't suppress), and its lift was missed.
        let four = threeRest + [TouchPoint(id: 4, x: 0.7, y: 0.5)]
        _ = pipeline.process(TouchReport(touching: four, beganCount: 4, lifted: false), at: 1.00, pointerButtonDown: false)

        // Incoming 3-finger gesture's Dock .began arrives at 1.14 before its touch frames -> passes through.
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.14, exposeActive: false))

        // A transient skipped empty touch report intervenes before the fresh 3-finger touch set.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.145, pointerButtonDown: false),
            []
        )

        // Fresh 3-finger touch set arrives at 1.15, triggering accepted.restart = true.
        let fresh = [
            TouchPoint(id: 31, x: 0.4, y: 0.5),
            TouchPoint(id: 32, x: 0.5, y: 0.5),
            TouchPoint(id: 33, x: 0.6, y: 0.5)
        ]
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: fresh, beganCount: 3, lifted: false), at: 1.15, pointerButtonDown: false),
            [.began]
        )
        // Must preserve passedThroughDock from t=1.14 despite the skipped report so Grindow does not double-switch.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(fresh, dx: 0.12), beganCount: 0, lifted: false), at: 1.18, pointerButtonDown: false),
            [.swipe(.right, nativeDockPassedThrough: true)]
        )
    }

    func testInteractiveHorizontalDragStreamsProgressCommitsAndClampsNonAdjacentSide() {
        var drag = InteractiveHorizontalDrag()
        let rightOnlyPlan = InteractiveHorizontalPlan(
            displayID: "D1",
            leftTargetSpaceID: nil,
            rightTargetSpaceID: 42,
            pointX: 500,
            pointY: 500
        )

        // Start 3 fingers
        XCTAssertEqual(drag.update(contacts: threeRest, at: 1.00, invertSwipes: true) { _ in rightOnlyPlan }, [])

        // Fingers move left (invertSwipes: true -> navigate right): locks & begins live drag.
        let beganActions = drag.update(contacts: moved(threeRest, dx: -0.03), at: 1.02, invertSwipes: true) { dir in
            XCTAssertEqual(dir, .right)
            return rightOnlyPlan
        }
        XCTAssertTrue(drag.isActive)
        XCTAssertEqual(beganActions.count, 2)
        if case .began(let p) = beganActions[0] { XCTAssertEqual(p, 0, accuracy: 0.0001) } else { XCTFail("Expected .began") }
        if case .changed(let p) = beganActions[1] { XCTAssertEqual(p, 0.03 * SwipeResponse.gain, accuracy: 0.001) } else { XCTFail("Expected .changed") }

        // Reversing past 0 clamps at 0.0 because left side is not adjacent.
        let reversed = drag.update(contacts: moved(threeRest, dx: 0.10), at: 1.04, invertSwipes: true) { _ in rightOnlyPlan }
        if case .changed(let p)? = reversed.first { XCTAssertEqual(p, 0.0, accuracy: 0.0001) } else { XCTFail("Expected clamped 0.0") }

        // Lifting at 0.0 cancels cleanly (rubber-band back).
        let cancelActions = drag.finishOnLift()
        XCTAssertFalse(drag.isActive)
        if case .cancelled(_, let outcome)? = cancelActions.first {
            XCTAssertFalse(outcome.committed)
            XCTAssertNil(outcome.targetSpaceID)
        } else {
            XCTFail("Expected .cancelled")
        }

        // Now drag far enough right and lift -> commits to space 42.
        _ = drag.update(contacts: threeRest, at: 2.00, invertSwipes: true) { _ in rightOnlyPlan }
        _ = drag.update(contacts: moved(threeRest, dx: -0.03), at: 2.02, invertSwipes: true) { _ in rightOnlyPlan }
        _ = drag.update(contacts: moved(threeRest, dx: -0.20), at: 2.06, invertSwipes: true) { _ in rightOnlyPlan }
        let commitActions = drag.finishOnLift()
        XCTAssertFalse(drag.isActive)
        if case .ended(let p, let v, let outcome)? = commitActions.first {
            XCTAssertGreaterThanOrEqual(p, 0.50)
            XCTAssertGreaterThanOrEqual(v, 16.0)
            XCTAssertLessThanOrEqual(v, 36.0)
            XCTAssertTrue(outcome.committed)
            XCTAssertEqual(outcome.targetSpaceID, 42)
        } else {
            XCTFail("Expected .ended commit")
        }
    }

    func testInteractiveHorizontalDragAbortsCleanlyOnExtraFinger() {
        var drag = InteractiveHorizontalDrag()
        let plan = InteractiveHorizontalPlan(displayID: "D1", leftTargetSpaceID: 1, rightTargetSpaceID: 3, pointX: 0, pointY: 0)
        _ = drag.update(contacts: threeRest, at: 1.00, invertSwipes: true) { _ in plan }
        _ = drag.update(contacts: moved(threeRest, dx: -0.05), at: 1.02, invertSwipes: true) { _ in plan }
        XCTAssertTrue(drag.isActive)

        let aborted = drag.abort()
        XCTAssertFalse(drag.isActive)
        if case .cancelled(_, let outcome)? = aborted.first {
            XCTAssertFalse(outcome.committed)
        } else {
            XCTFail("Expected .cancelled on abort")
        }
    }

    func testVerticalDragDuringNativeGlideDoesNotDoubleCountTheHorizontalStep() {
        var plan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 4, direction: .up, targetSpaceID: 2,
            stripDelta: -2, pointX: 0, pointY: 0, followsPendingSwitch: true
        )
        // Space 5 -> 4 is still settling while the next drag goes from 4 -> 2.
        XCTAssertEqual(plan.initialDelta(liveDelta: -3), -2)
        XCTAssertEqual(plan.initialDelta(liveDelta: -2), -2)
        XCTAssertNil(plan.initialDelta(liveDelta: nil))
        plan.followsPendingSwitch = false
        XCTAssertEqual(plan.initialDelta(liveDelta: -3), -3)
        XCTAssertEqual(plan.initialDelta(liveDelta: 0), 0)
    }

    func testEqualTravelHasMatchingResponseOnBothAxes() {
        for invert in [false, true] {
            for sign: Float in [-1, 1] {
                for (distance, duration) in [(0.013, 0.1), (0.023, 0.01), (0.026, 0.01),
                                             (0.04, 0.02), (0.05, 0.2), (0.12, 0.5), (0.14, 0.5), (0.5, 0.5)] {
                    var native = InteractiveHorizontalDrag()
                    var overlay = InteractiveOverlayDrag()
                    let dx = sign * Float(distance)
                    let h = InteractiveHorizontalPlan(displayID: "D", leftTargetSpaceID: 2,
                                                      rightTargetSpaceID: 3, pointX: 0, pointY: 0)
                    _ = native.update(contacts: threeRest, at: 0, invertSwipes: invert) { _ in h }
                    _ = overlay.update(contacts: threeRest, at: 0, invertSwipes: invert) { _ in nil }
                    _ = native.update(contacts: moved(threeRest, dx: dx), at: duration, invertSwipes: invert) { _ in h }
                    _ = overlay.update(contacts: moved(threeRest, dy: dx), at: duration, invertSwipes: invert) { direction in
                        InteractiveOverlayPlan(displayID: "D", originSpaceID: 1, direction: direction,
                                               targetSpaceID: direction == .up ? 3 : 2, stripDelta: 2,
                                               pointX: 0, pointY: 0)
                    }
                    XCTAssertEqual(native.previewTargetSpaceID, overlay.previewTargetSpaceID)
                    guard case .finished(_, let progress, _, let committed)? = overlay.finishOnLift().first else {
                        return XCTFail("Vertical drag never locked at travel \(distance)")
                    }
                    switch native.finishOnLift().first {
                    case .ended(let p, _, let outcome), .cancelled(let p, let outcome):
                        XCTAssertEqual(progress, abs(p), accuracy: 0.0001)
                        XCTAssertEqual(committed, outcome.committed)
                    default: XCTFail("Horizontal drag never locked")
                    }
                }
            }
        }
    }

    func testInteractiveOverlayDragTracksVerticalRowAndRubberBandsEdge() {
        var drag = InteractiveOverlayDrag()
        let downPlan = InteractiveOverlayPlan(
            displayID: "D1",
            originSpaceID: 10,
            direction: .down,
            targetSpaceID: 30,
            stripDelta: 2,
            pointX: 500,
            pointY: 500
        )

        // Start 3 fingers, move up (invertSwipes: true -> navigate .down).
        XCTAssertEqual(drag.update(contacts: threeRest, at: 1.00, invertSwipes: true) { _ in downPlan }, [])
        let began = drag.update(contacts: moved(threeRest, dy: 0.03), at: 1.02, invertSwipes: true) { dir in
            XCTAssertEqual(dir, .down)
            return downPlan
        }
        XCTAssertTrue(drag.isActive)
        if case .began(let p, let prog)? = began.first {
            XCTAssertEqual(p, downPlan)
            XCTAssertGreaterThan(prog, 0.05)
        } else {
            XCTFail("Expected .began")
        }

        // Drag far enough -> preview target activates and lift commits.
        _ = drag.update(contacts: moved(threeRest, dy: 0.16), at: 1.06, invertSwipes: true) { _ in downPlan }
        XCTAssertEqual(drag.previewTargetSpaceID, 30)
        let commit = drag.finishOnLift()
        XCTAssertFalse(drag.isActive)
        if case .finished(let p, _, _, let committed)? = commit.first {
            XCTAssertEqual(p, downPlan)
            XCTAssertTrue(committed)
        } else {
            XCTFail("Expected committed finish")
        }

        // Edge drag (targetSpaceID == nil) smoothly rubber-bands below limit and never commits.
        let edgePlan = InteractiveOverlayPlan(
            displayID: "D1",
            originSpaceID: 10,
            direction: .up,
            targetSpaceID: nil,
            stripDelta: 0,
            pointX: 500,
            pointY: 500
        )
        _ = drag.update(contacts: threeRest, at: 2.00, invertSwipes: true) { _ in edgePlan }
        let first = drag.update(contacts: moved(threeRest, dy: -0.012), at: 2.01, invertSwipes: true) { _ in edgePlan }
        guard case .began(_, let start)? = first.first else { return XCTFail("Expected edge lock") }
        XCTAssertLessThan(start, 0.002, "Crossing the lock threshold should barely move the screen")
        let flick = drag.update(contacts: moved(threeRest, dy: -0.16), at: 2.04, invertSwipes: true) { _ in edgePlan }
        guard case .changed(let travel)? = flick.first else { return XCTFail("Expected edge travel") }
        XCTAssertGreaterThan(travel, 0.02)
        XCTAssertLessThan(travel, 0.04, "An ordinary edge flick should reveal only a narrow strip")
        let stretched = drag.update(contacts: moved(threeRest, dy: -0.35), at: 2.06, invertSwipes: true) { _ in edgePlan }
        if case .changed(let prog)? = stretched.first {
            XCTAssertGreaterThan(prog, 0.05)
            XCTAssertLessThan(prog, drag.edgeRubberBandLimit)
            XCTAssertLessThan(prog, 0.055)
        } else {
            XCTFail("Expected damped edge progress")
        }
        let edgeFinish = drag.finishOnLift()
        if case .finished(_, _, _, let committed)? = edgeFinish.first {
            XCTAssertFalse(committed)
        } else {
            XCTFail("Expected uncommitted edge finish")
        }
    }

    func testTrackpadAspectRatioEqualizesHorizontalAndVerticalPhysicalTravel() {
        var overlay = InteractiveOverlayDrag()
        let rightPlan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 54, direction: .right,
            targetSpaceID: 3, stripDelta: -4, pointX: 500, pointY: 500
        )

        // MacBook trackpad (~1.6:1): a natural 14mm horizontal arc (dx=-0.085, dy=0.06)
        // is physically 1.42x wider than tall and must lock horizontal & commit!
        _ = overlay.update(contacts: threeRest, at: 1.00, invertSwipes: true, aspectRatio: 1.6) { _ in rightPlan }
        let began = overlay.update(
            contacts: moved(threeRest, dx: -0.085, dy: 0.06),
            at: 1.06,
            invertSwipes: true,
            aspectRatio: 1.6
        ) { dir in
            XCTAssertEqual(dir, .right)
            return rightPlan
        }
        XCTAssertTrue(overlay.isActive)
        if case .began(_, let progress)? = began.first {
            XCTAssertEqual(progress, 0.085 * 1.6 * SwipeResponse.gain, accuracy: 0.002)
        } else {
            XCTFail("Expected horizontal lock with MacBook aspect ratio")
        }
        if case .finished(_, _, _, let committed)? = overlay.finishOnLift(at: 1.07).first {
            XCTAssertTrue(committed)
        } else {
            XCTFail("Expected committed horizontal swipe")
        }
    }

    func testFastFlickWithLiftDecelerationAndDuplicateFramesCommits() {
        var overlay = InteractiveOverlayDrag()
        let rightPlan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 54, direction: .right,
            targetSpaceID: 3, stripDelta: -4, pointX: 500, pointY: 500
        )

        // Brisk short flick (dx = -0.055 -> progress ~ 0.143 < 0.20 distance threshold),
        // followed by two duplicate/stationary frames right before lift as skin leaves glass.
        _ = overlay.update(contacts: threeRest, at: 1.000, invertSwipes: true) { _ in rightPlan }
        _ = overlay.update(contacts: moved(threeRest, dx: -0.020), at: 1.010, invertSwipes: true) { _ in rightPlan }
        _ = overlay.update(contacts: moved(threeRest, dx: -0.055), at: 1.024, invertSwipes: true) { _ in rightPlan }
        // Two duplicate stationary frames (16ms total) + tiny 0.001 fingertip roll-off.
        _ = overlay.update(contacts: moved(threeRest, dx: -0.055), at: 1.032, invertSwipes: true) { _ in rightPlan }
        _ = overlay.update(contacts: moved(threeRest, dx: -0.054), at: 1.040, invertSwipes: true) { _ in rightPlan }

        guard case .finished(_, _, let vel, let committed)? = overlay.finishOnLift(at: 1.048).first else {
            return XCTFail("Expected finished action")
        }
        XCTAssertTrue(committed, "Fast flick with lift deceleration must commit instead of bouncing back")
        XCTAssertGreaterThan(vel, 1.0)
    }

    func testGentleFlickNearTenPercentCommitsWithoutMakingSmallMovementsTwitchy() {
        // Release measured on the MacBook trackpad. A short stroke with the
        // same speed, a slow drift, and a deliberate reversal should still cancel.
        for sign in [-1.0, 1.0] {
            let progress = sign * 0.097
            let velocity = sign * 0.71
            XCTAssertTrue(SwipeResponse.commits(progress: progress, velocity: velocity))
            XCTAssertFalse(SwipeResponse.commits(progress: sign * 0.04, velocity: velocity))
            XCTAssertFalse(SwipeResponse.commits(progress: sign * 0.108, velocity: sign * 0.27))
            XCTAssertFalse(SwipeResponse.commits(progress: progress, velocity: -velocity))
            XCTAssertFalse(SwipeResponse.commits(progress: progress, velocity: velocity, pulledBack: true))
        }
    }

    func testIntentionalPullbackAndLongPauseCancelCleanly() {
        var overlay = InteractiveOverlayDrag()
        let downPlan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 3, direction: .down,
            targetSpaceID: 45, stripDelta: 3, pointX: 500, pointY: 500
        )

        // 1. Drag out past 0.30 then intentionally pull back toward 0 -> must cancel.
        _ = overlay.update(contacts: threeRest, at: 1.00, invertSwipes: true) { _ in downPlan }
        _ = overlay.update(contacts: moved(threeRest, dy: 0.06), at: 1.04, invertSwipes: true) { _ in downPlan }
        _ = overlay.update(contacts: moved(threeRest, dy: 0.14), at: 1.08, invertSwipes: true) { _ in downPlan }
        _ = overlay.update(contacts: moved(threeRest, dy: 0.05), at: 1.14, invertSwipes: true) { _ in downPlan }
        if case .finished(_, _, _, let committed)? = overlay.finishOnLift(at: 1.16).first {
            XCTAssertFalse(committed, "Intentional pullback must cancel cleanly")
        } else {
            XCTFail("Expected cancel on pullback")
        }

        // 2. Drag slightly (below distance threshold), pause motionless for 120ms, lift -> must cancel.
        _ = overlay.update(contacts: threeRest, at: 2.00, invertSwipes: true) { _ in downPlan }
        _ = overlay.update(contacts: moved(threeRest, dy: 0.04), at: 2.02, invertSwipes: true) { _ in downPlan }
        if case .finished(_, _, _, let committed)? = overlay.finishOnLift(at: 2.15).first {
            XCTAssertFalse(committed, "Long pause below distance threshold must cancel cleanly")
        } else {
            XCTFail("Expected cancel after pause")
        }
    }

    func testEdgeFirstDetectedOnLiftDoesNotFlashAnOverlay() {
        var overlay = InteractiveOverlayDrag()
        let edge = InteractiveOverlayPlan(displayID: "D1", originSpaceID: 45, direction: .right,
                                          targetSpaceID: nil, stripDelta: 0, pointX: 500, pointY: 500)
        _ = overlay.update(contacts: threeRest, at: 1, invertSwipes: true) { _ in edge }
        let final = moved(threeRest, dx: -0.055)
        let actions = overlay.update(contacts: [], liftedContacts: final, at: 1.012, invertSwipes: true) { _ in edge }
        XCTAssertTrue(actions.isEmpty, "There was no visible drag to spring back")
        XCTAssertFalse(overlay.isActive)

        // A real drag into the edge still follows the finger and springs back.
        _ = overlay.update(contacts: threeRest, at: 1.020, invertSwipes: true) { _ in edge }
        XCTAssertFalse(overlay.update(contacts: final, at: 1.032, invertSwipes: true) { _ in edge }.isEmpty)
        guard case .finished(_, _, _, false)? = overlay.finishOnLift(at: 1.040).last else {
            return XCTFail("Expected a visible edge drag to cancel")
        }
    }

    func testStaggeredLiftAndSingleFrameFlickPreserveFinalTravel() {
        let rightPlan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 54, direction: .right,
            targetSpaceID: 3, stripDelta: -4, pointX: 500, pointY: 500
        )

        // Case 1: Active drag with tiny initial progress, then 1 finger lifts early while
        // the remaining 2 fingers + ended finger move to -0.06 -> must fold in and commit!
        var overlay = InteractiveOverlayDrag()
        _ = overlay.update(contacts: threeRest, at: 1.000, invertSwipes: true) { _ in rightPlan }
        _ = overlay.update(contacts: moved(threeRest, dx: -0.012), at: 1.008, invertSwipes: true) { _ in rightPlan }
        XCTAssertTrue(overlay.isActive)
        let movedAll = moved(threeRest, dx: -0.060)
        let staggered = overlay.update(
            contacts: Array(movedAll.prefix(2)),
            liftedContacts: [movedAll[2]],
            at: 1.018,
            invertSwipes: true
        ) { _ in rightPlan }
        guard case .finished(_, let progress, _, let committed)? = staggered.last else {
            return XCTFail("Expected finished action on staggered lift")
        }
        XCTAssertGreaterThanOrEqual(progress, 0.15)
        XCTAssertTrue(committed, "Staggered lift must preserve final motion and commit")

        // Case 2: Ultra-fast 1-frame flick where 1 finger already ended on frame 1!
        var fastOverlay = InteractiveOverlayDrag()
        _ = fastOverlay.update(contacts: threeRest, at: 2.000, invertSwipes: true) { _ in rightPlan }
        let fastMoved = moved(threeRest, dx: -0.055)
        let fastActions = fastOverlay.update(
            contacts: Array(fastMoved.prefix(2)),
            liftedContacts: [fastMoved[2]],
            at: 2.012,
            invertSwipes: true
        ) { _ in rightPlan }
        guard case .finished(_, let fastProg, _, let fastCommitted)? = fastActions.last else {
            return XCTFail("Expected 1-frame ultra-fast flick to lock and finish")
        }
        XCTAssertGreaterThan(fastProg, 0.12)
        XCTAssertTrue(fastCommitted)
    }

    func testBusyPlanRetriesOnNextFrameWithoutPermanentlyDeclining() {
        var horizontal = InteractiveHorizontalDrag()
        let hPlan = InteractiveHorizontalPlan(
            displayID: "D1", leftTargetSpaceID: 1, rightTargetSpaceID: 3, pointX: 0, pointY: 0
        )
        var isBusy = true
        _ = horizontal.update(contacts: threeRest, at: 1.000, invertSwipes: true) { _ in .ready(hPlan) }
        // Frame 1: previous switch still confirming -> returns .busy (must NOT decline!).
        let busyActions = horizontal.update(contacts: moved(threeRest, dx: -0.02), at: 1.008, invertSwipes: true) { _ in
            isBusy ? .busy : .ready(hPlan)
        }
        XCTAssertTrue(busyActions.isEmpty)
        XCTAssertFalse(horizontal.isActive)

        // Frame 2 (8ms later): switch confirmed -> locks seamlessly!
        isBusy = false
        let readyActions = horizontal.update(contacts: moved(threeRest, dx: -0.04), at: 1.016, invertSwipes: true) { _ in
            isBusy ? .busy : .ready(hPlan)
        }
        XCTAssertTrue(horizontal.isActive)
        XCTAssertEqual(readyActions.count, 2)

        // Same retry guarantee for InteractiveOverlayDrag.
        var overlay = InteractiveOverlayDrag()
        let oPlan = InteractiveOverlayPlan(
            displayID: "D1", originSpaceID: 3, direction: .down,
            targetSpaceID: 45, stripDelta: 3, pointX: 0, pointY: 0
        )
        isBusy = true
        _ = overlay.update(contacts: threeRest, at: 2.000, invertSwipes: true) { _ in .ready(oPlan) }
        XCTAssertTrue(overlay.update(contacts: moved(threeRest, dy: 0.02), at: 2.008, invertSwipes: true) { _ in
            isBusy ? .busy : .ready(oPlan)
        }.isEmpty)
        isBusy = false
        let oReady = overlay.update(contacts: moved(threeRest, dy: 0.04), at: 2.016, invertSwipes: true) { _ in
            isBusy ? .busy : .ready(oPlan)
        }
        XCTAssertTrue(overlay.isActive)
        XCTAssertEqual(oReady.count, 1)
    }

    func testTouchFilterReportsShortHoldState() {
        var pipeline = SwipeInputPipeline()
        _ = pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.00, pointerButtonDown: false)
        XCTAssertFalse(pipeline.isHoldingShortReport)
        // Transient empty frame -> held for partialHoldSeconds (60ms)
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false)
        XCTAssertTrue(pipeline.isHoldingShortReport)
        XCTAssertNil(pipeline.lastAccepted)
        // Resumed 3-finger frame clears hold immediately
        _ = pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.04), beganCount: 0, lifted: false), at: 1.04, pointerButtonDown: false)
        XCTAssertFalse(pipeline.isHoldingShortReport)
        XCTAssertNotNil(pipeline.lastAccepted)
    }

    func testSwipeAdjustmentsPersistAndResetIndependentlyOfPreset() throws {
        let suite = "Grindow.SwipeTests.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: prefs)
        XCTAssertEqual(settings.swipeSpeed, 1)
        XCTAssertEqual(settings.edgeBounceDistance, 0.055)
        settings.transitionSpeed = .quick
        settings.swipeSpeed = 1.6
        settings.edgeBounceDistance = 0
        let restored = AppSettings(defaults: prefs)
        XCTAssertEqual(restored.swipeSpeed, 1.6)
        XCTAssertEqual(restored.edgeBounceDistance, 0)
        restored.resetSwipeAdjustments()
        let reset = AppSettings(defaults: prefs)
        XCTAssertEqual(reset.transitionSpeed, .quick)
        XCTAssertEqual(reset.swipeSpeed, 1)
        XCTAssertEqual(reset.edgeBounceDistance, 0.055)

        prefs.set(0.0, forKey: "swipeSpeed")
        prefs.set(2.0, forKey: "edgeBounceDistance")
        let invalid = AppSettings(defaults: prefs)
        XCTAssertEqual(invalid.swipeSpeed, 1)
        XCTAssertEqual(invalid.edgeBounceDistance, 0.055)
    }

    func testSwipeSpeedScalesOverlayAndNativeRelease() {
        for preset in [TransitionSpeed.smooth, .quick] {
            let base = SwipeResponse.commitSlideDuration(remaining: 0.7, velocity: 4, speed: preset)
            let native = SwipeResponse.glideVelocity(speed: preset, rate: 1)
            for rate in [0.5, 1.0, 2.0] {
                XCTAssertEqual(SwipeResponse.commitSlideDuration(remaining: 0.7, velocity: 4, speed: preset, rate: rate),
                               base / rate, accuracy: 0.0001)
                XCTAssertEqual(SwipeResponse.glideVelocity(speed: preset, rate: rate), native * rate)
            }
        }
    }

    func testEdgeDistanceScalesOnlyRubberBandTravel() throws {
        func travel(limit: Double, target: UInt64?) throws -> Double {
            var drag = InteractiveOverlayDrag()
            drag.edgeRubberBandLimit = limit
            let plan = InteractiveOverlayPlan(displayID: "D", originSpaceID: 3, direction: .down,
                                              targetSpaceID: target, stripDelta: 0, pointX: 0, pointY: 0)
            _ = drag.update(contacts: threeRest, at: 1, invertSwipes: true) { _ in plan }
            let actions = drag.update(contacts: moved(threeRest, dy: 0.16), at: 1.06, invertSwipes: true) { _ in plan }
            guard case .began(_, let progress) = try XCTUnwrap(actions.first) else {
                XCTFail("Expected a drag")
                return -1
            }
            return progress
        }
        let normal = try travel(limit: 0.055, target: nil)
        XCTAssertEqual(try travel(limit: 0, target: nil), 0)
        XCTAssertEqual(try travel(limit: 0.11, target: nil), normal * 2, accuracy: 0.0001)
        XCTAssertEqual(try travel(limit: 0, target: 45), try travel(limit: 0.14, target: 45))
    }

    func testCommitSlideDurationScalesSnappilyWithVelocityAndRemaining() {
        let slowSmooth = SwipeResponse.commitSlideDuration(remaining: 0.85, velocity: 0.5, speed: .smooth)
        let fastSmooth = SwipeResponse.commitSlideDuration(remaining: 0.85, velocity: 6.0, speed: .smooth)
        let fastQuick = SwipeResponse.commitSlideDuration(remaining: 0.85, velocity: 6.0, speed: .quick)
        XCTAssertLessThan(fastSmooth, slowSmooth)
        XCTAssertLessThan(fastQuick, fastSmooth)
        XCTAssertGreaterThanOrEqual(fastSmooth, 0.072)
        XCTAssertLessThanOrEqual(slowSmooth, 0.155)
        XCTAssertGreaterThanOrEqual(fastQuick, 0.052)
        XCTAssertLessThanOrEqual(fastQuick, 0.100)
    }

    func testVelocityTrackerIgnoresCoalescedSubMillisecondBurstsAndTracksZeroCrossing() {
        var tracker = SwipeVelocityTracker()
        tracker.record(progress: 0.0, at: 1.000)
        tracker.record(progress: 0.12, at: 1.012)
        // Sub-2ms noisy micro-step backward must NOT flip release velocity negative or spike wildly.
        tracker.record(progress: 0.119, at: 1.0125)
        let rel = tracker.evaluateRelease(progress: 0.119, at: 1.015)
        XCTAssertFalse(rel.pulledBack)
        XCTAssertGreaterThan(rel.velocity, 5.0)

        // Crossing zero cleanly resets pullback tracking for the opposite direction.
        tracker.record(progress: -0.10, at: 1.040)
        tracker.record(progress: -0.22, at: 1.060)
        let flipped = tracker.evaluateRelease(progress: -0.22, at: 1.065)
        XCTAssertFalse(flipped.pulledBack)
        XCTAssertLessThan(flipped.velocity, -2.0)
    }

    func testOneFrameHorizontalFlickEmitsAllThreePhasesAndPreservesLastActivePlan() {
        var drag = InteractiveHorizontalDrag()
        let plan = InteractiveHorizontalPlan(
            displayID: "D1", leftTargetSpaceID: 1, rightTargetSpaceID: 3, pointX: 720, pointY: 450
        )
        // Frame 0: 3 fingers land.
        XCTAssertTrue(drag.update(contacts: threeRest, at: 1.000, invertSwipes: true, aspectRatio: 1.55) { _ in plan }.isEmpty)
        // Frame 1 (10ms later): ultra-fast flick ends on the very next frame via liftedContacts.
        let actions = drag.update(
            contacts: [],
            liftedContacts: moved(threeRest, dx: -0.055),
            at: 1.010,
            invertSwipes: true,
            aspectRatio: 1.55
        ) { _ in plan }

        // Must emit .began(0), .changed(progress), .ended(progress, velocity, committed)
        // so WindowServer always receives all three Dock-swipe phases, and preserve lastActivePlan.
        XCTAssertEqual(actions.count, 3)
        XCTAssertEqual(drag.lastActivePlan, plan)
        guard actions.count == 3,
              case .began(let beganProgress) = actions[0],
              case .changed(let changedProgress) = actions[1],
              case .ended(let endedProgress, let velocity, let outcome) = actions[2] else {
            return XCTFail("Expected [.began, .changed, .ended], got \(actions)")
        }
        XCTAssertEqual(beganProgress, 0, accuracy: 0.0001)
        XCTAssertGreaterThan(changedProgress, 0.20)
        XCTAssertEqual(endedProgress, changedProgress, accuracy: 0.0001)
        XCTAssertGreaterThan(velocity, 15.0)
        XCTAssertEqual(outcome, InteractiveHorizontalOutcome(displayID: "D1", committed: true, targetSpaceID: 3))
    }
}
