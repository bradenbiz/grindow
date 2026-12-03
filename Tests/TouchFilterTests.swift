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

    func testMidSwipePartialReportDoesNotClearFourFingerLatch() {
        var pipeline = SwipeInputPipeline()
        let four = threeRest + [TouchPoint(id: 4, x: 0.7, y: 0.5)]

        _ = pipeline.process(TouchReport(touching: four, beganCount: 4, lifted: false), at: 1.00, pointerButtonDown: false)
        XCTAssertTrue(pipeline.hasExtraFingers)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .vertical, at: 1.01, axisClaimedByMacOS: true, exposeActive: false))

        // Transient empty report must not clear the 4-finger latch.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: false), at: 1.02, pointerButtonDown: false)
        XCTAssertTrue(pipeline.hasExtraFingers)

        // Uneven lift back to 3 fingers still stays latched and does not fire or suppress.
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dy: 0.2), beganCount: 0, lifted: true), at: 1.04, pointerButtonDown: false),
            []
        )
        XCTAssertTrue(pipeline.hasExtraFingers)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .vertical, at: 1.05, axisClaimedByMacOS: true, exposeActive: false))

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
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.01, axisClaimedByMacOS: true, exposeActive: false))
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
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.00, axisClaimedByMacOS: true, exposeActive: false))

        // 2. If Dock's .began arrived BEFORE gesture tap saw 3 fingers (passed through),
        //    subsequent swipe on the same axis reports nativeDockPassedThrough = true (no double switch).
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 1.01, pointerButtonDown: false),
            [.began]
        )
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: 0.12), beganCount: 0, lifted: false), at: 1.03, pointerButtonDown: false),
            [.swipe(.right, nativeDockPassedThrough: true)]
        )
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 1.10, pointerButtonDown: false)

        // 3. Normal ordering (3 fingers down first, then Dock .began) -> suppressed, swipe owned by Grindow.
        _ = pipeline.process(TouchReport(touching: threeRest, beganCount: 3, lifted: false), at: 2.00, pointerButtonDown: false)
        XCTAssertTrue(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 2.02, axisClaimedByMacOS: true, exposeActive: false))
        XCTAssertEqual(
            pipeline.process(TouchReport(touching: moved(threeRest, dx: -0.12), beganCount: 0, lifted: false), at: 2.04, pointerButtonDown: false),
            [.swipe(.left, nativeDockPassedThrough: false)]
        )

        // 4. After fingers lift, a Magic Mouse swipe 50 ms later MUST NOT be suppressed.
        _ = pipeline.process(TouchReport(touching: [], beganCount: 0, lifted: true), at: 2.10, pointerButtonDown: false)
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 2.15, axisClaimedByMacOS: true, exposeActive: false))
    }

    func testDockPassThroughPreservedAcrossMissedLiftFreshFingerRestart() {
        var pipeline = SwipeInputPipeline()

        // Previous gesture had 4 fingers (so Dock won't suppress), and its lift was missed.
        let four = threeRest + [TouchPoint(id: 4, x: 0.7, y: 0.5)]
        _ = pipeline.process(TouchReport(touching: four, beganCount: 4, lifted: false), at: 1.00, pointerButtonDown: false)

        // Incoming 3-finger gesture's Dock .began arrives at 1.14 before its touch frames -> passes through.
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.14, axisClaimedByMacOS: true, exposeActive: false))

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
}
