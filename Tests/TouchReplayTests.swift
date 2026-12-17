import AppKit
import XCTest
@testable import GrindowCore
@testable import RecordTouches

final class TouchReplayTests: XCTestCase {
    private let fixtures = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().appendingPathComponent("Fixtures/Touches")

    private func load(_ file: URL) throws -> Recording {
        try JSONDecoder().decode(Recording.self, from: Data(contentsOf: file))
    }

    private struct Replay {
        var swipes: [SwipeDirection] = []
        var delivered: [Recording.Frame] = []
        var suppressed: [Recording.Frame] = []
    }

    /// Recreate only fields used by shouldSuppressScroll. No event is ever posted.
    private func wheel(_ scroll: Recording.Scroll) throws -> CGEvent {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: scroll.dy, wheel2: scroll.dx, wheel3: 0))
        event.flags = scroll.zoom ? .maskControl : []
        event.setIntegerValueField(.eventSourceUnixProcessID, value: scroll.hardware ? 0 : 1)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: scroll.continuous ? 1 : 0)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: scroll.phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: scroll.momentum)
        XCTAssertEqual(Recording.Scroll(event), scroll)
        return event
    }

    /// File order breaks timestamp ties. Pass relative seconds directly to both
    /// state machines so no wall-clock sleeps or system event taps are needed.
    private func replay(_ recording: Recording) throws -> Replay {
        var pipeline = SwipeInputPipeline()
        var drag = InteractiveOverlayDrag()
        var previousIDs = Set<Int32>()
        var previousTime: TimeInterval = 0
        var result = Replay()

        for (index, frame) in recording.frames.enumerated() {
            guard frame.t >= previousTime, (frame.scroll == nil) != (frame.touches == nil) else {
                throw InvalidFrame(scenario: recording.scenario, index: index)
            }
            previousTime = frame.t
            if let scroll = frame.scroll {
                if pipeline.shouldSuppressScroll(try wheel(scroll), at: frame.t) {
                    result.suppressed.append(frame)
                } else {
                    result.delivered.append(frame)
                }
                continue
            }

            // Only legacy traces need phase inference. An explicit empty report
            // with lifted=false is a partial frame, not a finger lift.
            let contacts = try XCTUnwrap(frame.touches).filter { ($0.state ?? 4) == 4 }
                .map { TouchPoint(id: $0.id, x: $0.x, y: $0.y) }
            let ids = Set(contacts.map(\.id))
            guard ids.count == contacts.count else {
                throw InvalidFrame(scenario: recording.scenario, index: index)
            }
            let report = TouchReport(touching: contacts,
                                     beganCount: frame.beganCount ?? ids.subtracting(previousIDs).count,
                                     lifted: frame.lifted ?? !previousIDs.isSubset(of: ids))
            previousIDs = ids
            for output in pipeline.process(report, at: frame.t, pointerButtonDown: false) {
                if case .swipe(let direction, _) = output { result.swipes.append(direction) }
            }

            // As in GestureInterceptor, the interactive drag can claim vertical
            // motion before the discrete swipe. Supply a local plan, never a UI.
            guard let accepted = pipeline.lastAccepted else { continue }
            if accepted.restart || pipeline.hasExtraFingers { _ = drag.abort() }
            guard !pipeline.hasExtraFingers else { continue }
            let actions = drag.update(contacts: accepted.touches, at: frame.t, invertSwipes: false) { direction in
                InteractiveOverlayPlan(displayID: "test", originSpaceID: 1, direction: direction,
                                       targetSpaceID: 2, stripDelta: 1, pointX: 0, pointY: 0)
            }
            for case .began(let plan, _) in actions where DockSwipeAxis(direction: plan.direction) == .vertical {
                pipeline.claimVerticalDrag()
            }
        }
        return result
    }

    private struct InvalidFrame: Error {
        let scenario: String
        let index: Int
    }

    /// On a physical trace the number of ticks varies. Check every event from
    /// the first sign of a new stream, even if the wheel beats the contacts.
    private func assertNewScrollDelivered(_ trace: Recording, _ result: Replay) throws {
        let swipe = trace.frames.drop(while: { $0.touches?.count != 3 })
        let lift = try XCTUnwrap(swipe.firstIndex { $0.lifted == true && $0.touches?.isEmpty == true })
        let fresh = trace.frames[(lift + 1)...].drop { frame in
            let phase = frame.scroll?.phase ?? 0
            return (frame.beganCount ?? 0) == 0 &&
                phase != CGScrollPhase.began.rawValue && phase != CGScrollPhase.mayBegin.rawValue
        }
        XCTAssertTrue(fresh.contains { $0.touches?.count == 2 }, "Missing fresh two-finger contacts")
        let expected = fresh.compactMap(\.scroll)
        XCTAssertTrue(expected.contains { $0.dy != 0 }, "Missing new scroll motion")
        XCTAssertEqual(result.delivered.suffix(expected.count).compactMap(\.scroll), expected)
    }

    func testBoundedCaptureStoresOnlyRelativeTimeAndScrollMetadata() throws {
        // Drive the callback with an in-memory wheel, without installing a tap.
        let capture = Capture(scenario: "synthetic", start: 100)
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                          wheel1: -7, wheel2: 12, wheel3: 0))
        event.setIntegerValueField(.eventSourceUnixProcessID, value: 42)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.changed.rawValue))
        event.flags = [.maskControl, .maskShift]
        capture.receive(.scrollWheel, event, at: 99)
        capture.receive(.scrollWheel, event, at: 101)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
        capture.receive(.scrollWheel, event, at: 101.125)
        capture.receive(.scrollWheel, event, at: 100 + Double(Capture.seconds))

        let data = try JSONEncoder().encode(capture.recording)
        let trace = try JSONDecoder().decode(Recording.self, from: data)
        XCTAssertEqual(trace.frames.map(\.t), [0, 0.125])
        let scroll = try XCTUnwrap(trace.frames.first?.scroll)
        XCTAssertEqual(scroll.dx, 12)
        XCTAssertEqual(scroll.dy, -7)
        XCTAssertTrue(scroll.zoom)
        XCTAssertFalse(scroll.hardware)
        XCTAssertEqual(trace.frames.compactMap(\.scroll?.continuous), [true, false])
        XCTAssertEqual(try replay(trace).delivered.count, 2)

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let frame = try XCTUnwrap((json["frames"] as? [[String: Any]])?.first)
        let fields = try XCTUnwrap(frame["scroll"] as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["scenario", "frames"])
        XCTAssertEqual(Set(frame.keys), ["t", "scroll"])
        XCTAssertEqual(Set(fields.keys), ["dx", "dy", "phase", "momentum", "continuous", "hardware", "zoom"])
    }

    func testSyntheticFastReturnBlocksMotionThroughStaggeredLiftAndMomentum() throws {
        let trace = try load(fixtures.appendingPathComponent("Synthetic/fast-return.json"))
        let result = try replay(trace)
        XCTAssertEqual(result.swipes, [.up, .down])
        let unfiltered = trace.frames.compactMap(\.scroll).reduce(0) { $0 + $1.dy }
        XCTAssertEqual(unfiltered, 744)
        XCTAssertEqual(result.suppressed.count, 24)
        // The zero-delta end events still reach the app.
        XCTAssertEqual(result.delivered.map(\.t), [0.315, 0.65])
        XCTAssertEqual(result.delivered.compactMap(\.scroll?.dy), [0, 0])
    }

    func testSyntheticImmediateTwoFingerScrollInBothOrders() throws {
        var trace = try load(fixtures.appendingPathComponent("Synthetic/swipe-then-scroll.json"))
        let begin = try XCTUnwrap(trace.frames.firstIndex { $0.scroll?.phase == Int64(CGScrollPhase.began.rawValue) })
        let pair = try XCTUnwrap(trace.frames.firstIndex { $0.beganCount == 2 })
        XCTAssertEqual(trace.frames[begin].t, trace.frames[pair].t)
        for touchFirst in [false, true] {
            if touchFirst { trace.frames.swapAt(begin, pair) }
            let result = try replay(trace)
            try assertNewScrollDelivered(trace, result)
            XCTAssertEqual(result.swipes, [.up])
            XCTAssertEqual(result.suppressed.map(\.t), [0.045])
            XCTAssertEqual(result.delivered.map(\.t), [0.05, 0.061, 0.071, 0.08, 0.09])
            XCTAssertEqual(result.delivered.compactMap(\.scroll?.dy), [-11, -13, 0, -7, 0])
        }
    }

    func testReplayPreservesEqualTimeOrderAndTailDeadline() throws {
        let trace = try load(fixtures.appendingPathComponent("Synthetic/swipe-then-scroll.json"))
        let swipe = Array(trace.frames.prefix { $0.scroll == nil }) // lift at 40 ms
        let scrolls = trace.frames.compactMap(\.scroll)
        let momentum = try XCTUnwrap(scrolls.first)
        let changed = try XCTUnwrap(scrolls.first { $0.phase == CGScrollPhase.changed.rawValue })
        let pair = try XCTUnwrap(trace.frames.first { $0.beganCount == 2 })
        let tied = try replay(Recording(scenario: trace.scenario, frames: swipe + [
            .init(t: pair.t, scroll: momentum), pair, .init(t: pair.t, scroll: changed)
        ]))
        XCTAssertEqual(tied.suppressed.compactMap(\.scroll), [momentum])
        XCTAssertEqual(tied.delivered.compactMap(\.scroll), [changed])

        let timed = try replay(Recording(scenario: trace.scenario, frames: swipe + [
            .init(t: 0.189, scroll: changed), .init(t: 0.191, scroll: changed)
        ]))
        XCTAssertEqual(timed.suppressed.map(\.t), [0.189])
        XCTAssertEqual(timed.delivered.map(\.t), [0.191])
    }

    func testLegacyTouchOnlyRecording() throws {
        let json = """
        {"scenario":"three-up","frames":[
          {"t":0,"touches":[{"id":1,"state":4,"x":0.4,"y":0.5},{"id":2,"state":4,"x":0.5,"y":0.5},
                            {"id":3,"state":4,"x":0.6,"y":0.5},{"id":4,"state":1,"x":0.7,"y":0.5}]},
          {"t":0.04,"touches":[{"id":1,"state":4,"x":0.4,"y":0.6},{"id":2,"state":4,"x":0.5,"y":0.6},
                               {"id":3,"state":4,"x":0.6,"y":0.6}]},
          {"t":0.06,"touches":[]}
        ]}
        """
        let trace = try JSONDecoder().decode(Recording.self, from: Data(json.utf8))
        XCTAssertEqual(try replay(trace).swipes, [.up])
    }

    /// Physical traces are optional and stay local, separate from synthetic coverage.
    func testRecordedGestures() throws {
        let expected: [String: [SwipeDirection]] = [
            "three-up": [.up], "three-down": [.down], "three-left": [.left], "three-right": [.right],
            "three-slow-up": [.up], "three-small": [], "two-scroll": [], "four-up": [],
            "four-staggered-up": [], "four-staggered-left": [], "four-lift-early": [],
            "fast-return": [.up, .down], "swipe-then-scroll": [.up]
        ]
        let manager = FileManager.default
        let local = fixtures.appendingPathComponent("Local")
        let directories = manager.fileExists(atPath: local.path) ? [fixtures, local] : [fixtures]
        let files = try directories.flatMap { try manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .filter { $0.pathExtension == "json" }
            .sorted { $0.path < $1.path }
        try XCTSkipIf(files.isEmpty, "No local physical trackpad recordings.")

        for file in files {
            let trace = try load(file)
            let result = try replay(trace)
            let name = trace.scenario
            XCTAssertEqual(result.swipes, try XCTUnwrap(expected[name], name), name)
            if name == "fast-return" {
                XCTAssertEqual(result.delivered.filter { $0.scroll?.dy != 0 }.map(\.t), [], name)
            } else if name == "swipe-then-scroll" {
                try assertNewScrollDelivered(trace, result)
            } else if name == "two-scroll" {
                XCTAssertTrue(result.suppressed.isEmpty, name)
                if trace.frames.contains(where: { $0.beganCount != nil }) {
                    XCTAssertTrue(result.delivered.compactMap(\.scroll).contains { $0.dy != 0 }, name)
                }
            }
        }
    }
}
