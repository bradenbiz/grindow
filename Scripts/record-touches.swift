#!/usr/bin/env swift
// From the repo root: swift Scripts/record-touches.swift fast-return
// See Tests/Fixtures/Touches/README.md. No event is suppressed or posted.

import AppKit

// One array preserves callback order even when two events have the same time.
// Old MultitouchSupport files have per-finger state instead of beganCount/lifted.
struct Recording: Codable {
    struct Touch: Codable {
        let id: Int32
        let x: Float
        let y: Float
        var state: Int32?
    }

    struct Scroll: Codable, Equatable {
        let dx: Int32
        let dy: Int32
        let phase: Int64
        let momentum: Int64
        let continuous: Bool
        let hardware: Bool
        let zoom: Bool

        init(_ event: CGEvent) {
            dx = Int32(clamping: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
            dy = Int32(clamping: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
            phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
            continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            hardware = event.getIntegerValueField(.eventSourceUnixProcessID) == 0
            zoom = event.flags.contains(.maskControl)
        }
    }

    struct Frame: Codable {
        let t: TimeInterval
        var touches: [Touch]?
        var beganCount: Int?
        var lifted: Bool?
        var scroll: Scroll?
    }

    let scenario: String
    var frames: [Frame] = []
}

private let scenarios: [String: String] = [
    "fast-return": "Swipe up with three fingers, then quickly back down. Lift one finger a little early.",
    "swipe-then-scroll": "Swipe up with three fingers, lift fully, then immediately scroll with two fingers.",
    "three-up": "Swipe up with three fingers.",
    "three-down": "Swipe down with three fingers.",
    "three-left": "Swipe left with three fingers.",
    "three-right": "Swipe right with three fingers.",
    "three-slow-up": "Swipe up with three fingers over about a second.",
    "three-small": "Move three fingers less than half a centimetre, then lift.",
    "two-scroll": "Scroll up with two fingers.",
    "four-up": "Swipe up with four fingers.",
    "four-staggered-up": "Land three fingers, add a fourth, then swipe up.",
    "four-staggered-left": "Land three fingers, add a fourth, then swipe left.",
    "four-lift-early": "Swipe up with four fingers, lifting one halfway through."
]

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("record-touches: \(message)\n".utf8))
    exit(1)
}

// Both sources arrive serially on the same run loop. Like GestureInterceptor,
// timestamp delivery with systemUptime, including scrolls after the final lift.
final class Capture {
    static let seconds = 5
    private(set) var recording: Recording
    private let start: TimeInterval
    private var firstTime: TimeInterval?
    private var interrupted = false
    private let ids = NSMutableDictionary()
    private var nextID: Int32 = 1

    init(scenario: String, start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        recording = Recording(scenario: scenario)
        self.start = start
    }

    func receive(_ type: CGEventType, _ event: CGEvent, at now: TimeInterval) {
        guard now >= start, now < start + Double(Self.seconds) else { return }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            interrupted = true
            CFRunLoopStop(CFRunLoopGetCurrent())
            return
        }
        let t = now - (firstTime ?? now)
        if type == .scrollWheel {
            recording.frames.append(.init(t: t, scroll: .init(event)))
        } else {
            guard type.rawValue == NSEvent.EventType.gesture.rawValue,
                  let gesture = NSEvent(cgEvent: event) else { return }
            var contacts: [Recording.Touch] = []
            var beganCount = 0
            var lifted = false
            for touch in gesture.allTouches() where touch.type == .indirect {
                let identity = touch.identity
                if !touch.phase.isDisjoint(with: [.ended, .cancelled]) {
                    lifted = true
                    ids.removeObject(forKey: identity)
                    continue
                }
                guard !touch.isResting, !touch.phase.isDisjoint(with: .touching) else { continue }
                // Use Objective-C value equality across fresh identity wrappers.
                // A transient missing contact without a lift keeps its ID.
                let id: Int32
                if let existing = ids.object(forKey: identity) as? Int32 {
                    id = existing
                } else {
                    id = nextID
                    ids.setObject(id, forKey: identity)
                    nextID += 1
                }
                let point = touch.normalizedPosition
                if touch.phase.contains(.began) { beganCount += 1 }
                contacts.append(.init(id: id, x: Float(point.x), y: Float(point.y)))
            }
            recording.frames.append(.init(t: t, touches: contacts, beganCount: beganCount, lifted: lifted))
        }
        if firstTime == nil { firstTime = now }
    }

    fileprivate func run() -> Recording {
        let mask = (CGEventMask(1) << NSEvent.EventType.gesture.rawValue)
            | (CGEventMask(1) << CGEventType.scrollWheel.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: { _, type, event, context in
                let capture = Unmanaged<Capture>.fromOpaque(context!).takeUnretainedValue()
                autoreleasepool { capture.receive(type, event, at: ProcessInfo.processInfo.systemUptime) }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { fail("listen-only tap unavailable with current permissions") }
        defer { CFMachPortInvalidate(tap) }
        guard let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else {
            fail("could not create event source")
        }
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .defaultMode)
        defer { CFRunLoopRemoveSource(loop, source, .defaultMode) }
        let remaining = start + Double(Self.seconds) - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, CFRunLoopRunInMode(.defaultMode, remaining, false) == .timedOut,
              !interrupted, CGEvent.tapIsEnabled(tap: tap) else {
            fail("event tap interrupted, discarding incomplete recording")
        }
        return recording
    }
}

private func main() throws {
    let args = CommandLine.arguments.dropFirst()
    guard args.count == 1, let name = args.first, let instruction = scenarios[name] else {
        print("Usage: swift Scripts/record-touches.swift <scenario>")
        print(scenarios.keys.sorted().joined(separator: ", "))
        if !args.isEmpty && args.first != "--help" { exit(1) }
        return
    }
    guard FileManager.default.fileExists(atPath: "Package.swift") else { fail("run from the repo root") }
    let directory = URL(fileURLWithPath: "Tests/Fixtures/Touches/Local", isDirectory: true)
    let file = directory.appendingPathComponent("\(name).json")
    print("macOS and Grindow can still act on these gestures. \(instruction)")
    print("Press Enter to record gestures and scrolling for \(Capture.seconds) seconds, or Ctrl-C to cancel.")
    guard isatty(STDIN_FILENO) != 0, readLine() == "" else { return }
    let recording = Capture(scenario: name).run()
    let scrollCount = recording.frames.filter { $0.scroll != nil }.count
    guard recording.frames.contains(where: { $0.touches?.isEmpty == false }) else {
        fail("no trackpad contacts received, nothing saved")
    }
    print("Stopped. \(recording.frames.count - scrollCount) touch reports, \(scrollCount) scroll events.")
    print("Save to \(file.path) (replaces this local scenario)? [y/N]")
    guard readLine()?.lowercased() == "y" else { return }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(recording).write(to: file, options: .atomic)
    print("Saved. Replay with swift test --jobs 1 --filter TouchReplayTests")
}

try main()
