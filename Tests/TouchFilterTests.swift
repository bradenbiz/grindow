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
        if case .changed(let p) = beganActions[1] { XCTAssertEqual(p, 0.066, accuracy: 0.001) } else { XCTFail("Expected .changed") }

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
            XCTAssertGreaterThanOrEqual(p, 0.43)
            XCTAssertGreaterThanOrEqual(v, 3.0)
            XCTAssertLessThanOrEqual(v, 12.0)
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
                    guard case .finished(_, let progress, let committed)? = overlay.finishOnLift().first else {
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
        if case .finished(let p, _, let committed)? = commit.first {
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
        _ = drag.update(contacts: moved(threeRest, dy: -0.03), at: 2.02, invertSwipes: true) { _ in edgePlan }
        let stretched = drag.update(contacts: moved(threeRest, dy: -0.35), at: 2.06, invertSwipes: true) { _ in edgePlan }
        if case .changed(let prog)? = stretched.first {
            XCTAssertGreaterThan(prog, 0.05)
            XCTAssertLessThan(prog, drag.edgeRubberBandLimit)
        } else {
            XCTFail("Expected damped edge progress")
        }
        let edgeFinish = drag.finishOnLift()
        if case .finished(_, _, let committed)? = edgeFinish.first {
            XCTAssertFalse(committed)
        } else {
            XCTFail("Expected uncommitted edge finish")
        }
    }
}
