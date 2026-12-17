import AppKit
import XCTest
@testable import GrindowCore

final class SwipeScrollTests: XCTestCase {
    private var pipeline = SwipeInputPipeline()

    @discardableResult
    private func fingers(_ count: Int, _ time: Double, y: Float = 0.5, new: Int = 0, lift: Bool = false) -> [SwipeInputPipeline.Output] {
        let points = (0..<count).map { TouchPoint(id: Int32($0), x: 0.4 + 0.1 * Float($0), y: y) }
        return pipeline.process(TouchReport(touching: points, beganCount: new, lifted: lift),
                                at: time, pointerButtonDown: false)
    }

    // Build real Quartz events in memory. Never post to the user's session.
    private func wheel(_ phase: CGScrollPhase? = .changed, momentum: Int64 = 0, delta: Int32 = 31) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                            wheel1: delta, wheel2: 0, wheel3: 0)!
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase?.rawValue ?? 0))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return event
    }

    func testFastReturnDoesNotScrollThroughStaggeredLiftAndMomentum() {
        var delivered: CGFloat = 0
        func send(_ event: CGEvent, _ time: Double) {
            if !pipeline.shouldSuppressScroll(event, at: time) {
                delivered += NSEvent(cgEvent: event)!.scrollingDeltaY
            }
        }

        fingers(3, 1, new: 3)
        XCTAssertEqual(fingers(3, 1.04, y: 0.64), [.swipe(.up, nativeDockPassedThrough: false)])
        fingers(0, 1.06, lift: true)
        fingers(3, 1.24, new: 3)
        XCTAssertEqual(fingers(3, 1.28, y: 0.36), [.swipe(.down, nativeDockPassedThrough: false)])
        send(wheel(.began), 1.281)
        fingers(2, 1.29, lift: true)
        send(wheel(), 1.30)
        fingers(0, 1.31, lift: true)
        send(wheel(), 1.312)
        send(wheel(.ended, delta: 0), 1.315)
        send(wheel(nil, momentum: 1), 1.32)
        for tick in 1...20 { send(wheel(nil, momentum: 2), 1.32 + Double(tick) * 0.016) }
        send(wheel(nil, momentum: 3, delta: 0), 1.65)
        XCTAssertEqual(delivered, 0, "The return swipe moved the app's scroll position")
    }

    func testVerticalScrollCanStartBetweenThirdContactAndInteractiveLock() {
        fingers(2, 1, new: 2)
        XCTAssertFalse(pipeline.watchesScroll(at: 1))
        fingers(3, 1.01, new: 1)
        XCTAssertTrue(pipeline.watchesScroll(at: 1.01))
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(.began, delta: 9), at: 1.021))
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(.changed, delta: 31), at: 1.03))

        // Without a vertical lock there's no reason to claim inertia or a
        // two-finger scroll. Horizontal wheel events can have a small Y delta.
        let horizontal = wheel(.changed, delta: 1)
        horizontal.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: 30)
        XCTAssertFalse(pipeline.shouldSuppressScroll(horizontal, at: 1.031))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.032))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.2))
        fingers(2, 1.21, lift: true)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.began), at: 1.22))
    }

    func testInteractiveLockProtectsBeforeDiscreteThresholdAndSurvivesPartialFrame() {
        fingers(3, 1, new: 3)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1), at: 1))
        XCTAssertEqual(fingers(3, 1.01, y: 0.52), [])
        pipeline.claimVerticalDrag()
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(.began), at: 1.012))
        fingers(2, 1.02)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(), at: 1.025))
        fingers(3, 1.03, y: 0.55)
        fingers(2, 1.04, lift: true)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(.began), at: 1.05))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.30))
    }

    func testTrackingStopsWatchingForHorizontalOwnershipOrPointerPress() {
        fingers(3, 1, new: 3)
        XCTAssertTrue(pipeline.handleDockSwipeBegan(axis: .horizontal, at: 1.01, exposeActive: false))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.02))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.02))
        fingers(0, 1.03, lift: true)
        fingers(3, 1.04, new: 3)
        pipeline.pointerPressed()
        XCTAssertFalse(pipeline.watchesScroll(at: 1.05))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.05))
    }

    func testMayBeginDoesNotReleaseSwipeMomentum() {
        // macOS 27 sent a zero-point mayBegin between momentum samples
        // during a rapid Space reversal, without a new direct scroll.
        for hintBeforeMomentum in [false, true] {
            pipeline.reset()
            fingers(3, 1, new: 3)
            fingers(3, 1.03, y: 0.63)
            fingers(0, 1.06, lift: true)
            XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.ended, delta: 0), at: 1.061))
            if hintBeforeMomentum {
                XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.mayBegin, delta: 0), at: 1.062))
            }
            XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1, delta: 30), at: 1.067))
            XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2, delta: 34), at: 1.072))
            if !hintBeforeMomentum {
                XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.mayBegin, delta: 0), at: 1.086))
            }
            XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2, delta: 37), at: 1.151))
            XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2, delta: 22), at: 1.273))
            XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 3, delta: 0), at: 1.274))
            XCTAssertFalse(pipeline.watchesScroll(at: 1.275))
        }
    }

    func testThirdFingerReturningDuringLiftDoesNotStartANewScroll() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.63)
        fingers(2, 1.06, lift: true)
        fingers(3, 1.062, new: 1)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(.changed, delta: 24), at: 1.062))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.ended, delta: 0), at: 1.062))
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1, delta: 51), at: 1.077))
        fingers(0, 1.077, lift: true)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.09))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.25))
    }

    func testPreviousMomentumEndDuringLiftDoesNotReleaseTheReturnSwipe() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.63)
        fingers(2, 1.06, lift: true)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.ended, delta: 0), at: 1.066))
        // macOS delivered the old momentum's end and the return swipe's
        // opposite momentum start together, before the last finger lifted.
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1, delta: -65), at: 1.066))
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2, delta: -709), at: 1.066))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 3, delta: 0), at: 1.066))
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1, delta: 53), at: 1.066))
        fingers(1, 1.072, lift: true)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.074))
        fingers(0, 1.085, lift: true)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.10))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 3, delta: 0), at: 1.11))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.12))
    }

    func testNewContactsDoNotPassOldMomentumBeforeDirectScrolling() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.63)
        fingers(0, 1.06, lift: true)
        fingers(1, 1.065, new: 1)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1), at: 1.067))
        fingers(2, 1.07, new: 1)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.072))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.began), at: 1.081))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1), at: 1.1))
    }

    func testFreshMovementCanStartWithoutBeganAndHintsCannotExtendTheTail() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.63)
        fingers(0, 1.06, lift: true)
        fingers(2, 1.07, new: 2)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.changed), at: 1.08))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.09))

        fingers(3, 2, new: 3)
        fingers(3, 2.03, y: 0.63)
        fingers(0, 2.06, lift: true)
        fingers(1, 2.17, new: 1)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.mayBegin, delta: 0), at: 2.18))
        XCTAssertTrue(pipeline.watchesScroll(at: 2.19))
        XCTAssertFalse(pipeline.watchesScroll(at: 2.22))
    }

    func testNewTwoFingerScrollImmediatelyAfterLiftWinsInEitherEventOrder() {
        for touchFirst in [true, false] {
            pipeline.reset()
            fingers(3, 1, new: 3)
            fingers(3, 1.03, y: 0.61)
            fingers(0, 1.04, lift: true)
            XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 1), at: 1.045))
            if touchFirst { fingers(2, 1.05, new: 2) }
            XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.began), at: 1.051))
            XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.06))
            XCTAssertFalse(pipeline.watchesScroll(at: 1.07))
        }
    }

    func testNewTwoFingerScrollCanReplaceAllThreeFingersInOneReport() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.63)
        fingers(2, 1.04, new: 2, lift: true)
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(nil, momentum: 2), at: 1.045))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(.began), at: 1.05))
        XCTAssertFalse(pipeline.watchesScroll(at: 1.06))
    }

    func testUnrelatedInputIsNeverSwallowed() {
        fingers(2, 1, new: 2)
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.01))
        fingers(3, 1.02, new: 1)
        fingers(3, 1.04, y: 0.35)
        let mouse = wheel()
        mouse.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        let synthesized = wheel()
        synthesized.setIntegerValueField(.eventSourceUnixProcessID, value: 42)
        let horizontal = wheel(delta: 0)
        horizontal.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: 50)
        let zoom = wheel()
        zoom.flags = .maskControl
        for event in [mouse, synthesized, horizontal, zoom, wheel(nil), wheel(.ended, delta: 0)] {
            XCTAssertFalse(pipeline.shouldSuppressScroll(event, at: 1.05))
        }
        XCTAssertTrue(pipeline.shouldSuppressScroll(wheel(), at: 1.06))
        pipeline.pointerPressed()
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 1.07))
    }

    func testExtraFingerResetMissedLiftAndNativeOwnershipFailOpen() {
        fingers(3, 1, new: 3)
        fingers(3, 1.03, y: 0.65)
        fingers(4, 1.04, new: 1)
        fingers(3, 1.05, lift: true)
        pipeline.claimVerticalDrag()
        XCTAssertFalse(pipeline.watchesScroll(at: 1.06))
        pipeline.reset()
        XCTAssertFalse(pipeline.handleDockSwipeBegan(axis: .vertical, at: 2, exposeActive: false))
        fingers(3, 2.01, new: 3)
        fingers(3, 2.04, y: 0.63)
        pipeline.claimVerticalDrag()
        XCTAssertFalse(pipeline.watchesScroll(at: 2.05))
        fingers(0, 2.06, lift: true)
        fingers(3, 3, new: 3)
        fingers(3, 3.04, y: 0.38)
        XCTAssertTrue(pipeline.watchesScroll(at: 3.06))
        XCTAssertFalse(pipeline.shouldSuppressScroll(wheel(), at: 4))
        pipeline.reset()
        XCTAssertFalse(pipeline.watchesScroll(at: 3.07))
    }
}
