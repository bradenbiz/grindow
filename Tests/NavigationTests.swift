import XCTest
@testable import GrindowCore

final class NavigationTests: XCTestCase {
    func testDisplayTopologyDoesNotUseAnotherDisplaysActiveSpace() {
        func entry(_ id: UInt64, _ type: Int = 0) -> [String: Any] { ["id64": id, "type": type] }
        let roster: [[String: Any]] = [
            ["Display Identifier": "Main", "Spaces": [entry(3), entry(4, 4)], "Current Space": ["id64": 4]],
            ["Display Identifier": "external", "Spaces": [entry(8), entry(9)], "Current Space": ["id64": 8]],
            ["Display Identifier": "ghost", "Spaces": [entry(99)], "Current Space": ["id64": 99]]
        ]
        let displays = DisplaySpaces.parse(roster, connected: ["main": "Built-in", "external": "External"], mainDisplayID: "main")
        XCTAssertEqual(displays.map(\.currentSpaceID), [4, 8])
        XCTAssertEqual(displays[0].spaces.map(\.id), [3, 4])
        XCTAssertEqual(displays[1].spaces.first?.index, 0)
        var missing = roster[1]
        missing.removeValue(forKey: "Current Space")
        XCTAssertEqual(DisplaySpaces.parse([missing], connected: ["external": "External"], mainDisplayID: "main").first?.currentSpaceID, 0)
    }

    func testDesktopLabelsSkipFullScreenSpaces() {
        func entry(_ id: UInt64, _ type: Int = 0) -> [String: Any] { ["id64": id, "type": type] }
        let roster: [[String: Any]] = [
            ["Display Identifier": "Main", "Spaces": [entry(1), entry(2, 4), entry(3)], "Current Space": ["id64": 1]]
        ]
        let spaces = DisplaySpaces.parse(roster, connected: ["main": "Built-in"], mainDisplayID: "main")[0].spaces
        XCTAssertEqual(spaces.map(\.label), ["Desktop 1", "Full Screen 1", "Desktop 2"])
        XCTAssertEqual(spaces.map(\.number), [1, 1, 2])
        XCTAssertEqual(spaces.map(\.index), [0, 1, 2])
    }

    func testFullScreenSpacesExtractAppNamesAndCompactLabels() {
        let singleFS: [String: Any] = [
            "id64": 10,
            "type": 4,
            "TileLayoutManager": ["TileSpaces": [["appName": "T3 Code (Nightly)"]]]
        ]
        let splitFS: [String: Any] = [
            "id64": 11,
            "type": 4,
            "TileLayoutManager": ["TileSpaces": [["appName": "Brave Browser"], ["appName": "Xcode"]]]
        ]
        let desktop: [String: Any] = ["id64": 12, "type": 0]
        let roster: [[String: Any]] = [
            ["Display Identifier": "Main", "Spaces": [singleFS, desktop, splitFS], "Current Space": ["id64": 10]]
        ]
        let spaces = DisplaySpaces.parse(roster, connected: ["main": "Built-in"], mainDisplayID: "main")[0].spaces
        XCTAssertEqual(spaces.map(\.label), ["T3 Code (Nightly)", "Desktop 1", "Brave Browser · Xcode"])
        XCTAssertEqual(spaces.map(\.appName), ["T3 Code (Nightly)", nil, "Brave Browser · Xcode"])
        XCTAssertEqual(spaces[0].compactLabel(customName: nil), "T3 Code")
        XCTAssertEqual(spaces[1].compactLabel(customName: nil), "1")
        XCTAssertEqual(spaces[2].compactLabel(customName: nil), "Brave")
        XCTAssertEqual(spaces[0].compactLabel(customName: "Agents"), "Agents")
        XCTAssertEqual(SpaceInfo.abbreviateAppName("1Password"), "1Password")

        // Without Screen Recording permission macOS omits TileSpaces[].appName, so fall back to PID lookup.
        let redactedFS: [String: Any] = [
            "id64": 20,
            "type": 4,
            "pid": 42838,
            "TileLayoutManager": ["TileSpaces": [["pid": 42838]]]
        ]
        let pidOnlySpaces = DisplaySpaces.parse(
            [["Display Identifier": "Main", "Spaces": [redactedFS], "Current Space": ["id64": 20]]],
            connected: ["main": "Built-in"],
            mainDisplayID: "main",
            resolveAppName: { pid in pid == 42838 ? "1Password" : nil }
        )[0].spaces
        XCTAssertEqual(pidOnlySpaces.map(\.label), ["1Password"])
        XCTAssertEqual(pidOnlySpaces.map(\.appName), ["1Password"])
    }

    func testNativeTrackpadGestureConflictMatrix() {
        let clear = NativeTrackpadGestures.Status(horizontalMode: 0, verticalMode: 0, threeFingerDrag: false, dockVerticalEnabled: true)
        XCTAssertFalse(clear.hasAnyConflict)
        XCTAssertFalse(clear.hasTrackpadSwipeConflict)

        let dockOnly = NativeTrackpadGestures.Status(horizontalMode: 2, verticalMode: 2, threeFingerDrag: false, dockVerticalEnabled: true)
        XCTAssertTrue(dockOnly.claimsHorizontalDockSwipe)
        XCTAssertFalse(dockOnly.claimsHorizontalPageSwipe)
        XCTAssertTrue(dockOnly.claimsVerticalSwipes)
        XCTAssertTrue(dockOnly.hasTrackpadSwipeConflict)

        let pagesMode = NativeTrackpadGestures.Status(horizontalMode: 1, verticalMode: 2, threeFingerDrag: false, dockVerticalEnabled: false)
        XCTAssertTrue(pagesMode.claimsHorizontalPageSwipe)
        XCTAssertFalse(pagesMode.claimsHorizontalDockSwipe)
        XCTAssertFalse(pagesMode.claimsVerticalSwipes)

        let dragOnly = NativeTrackpadGestures.Status(horizontalMode: 0, verticalMode: 0, threeFingerDrag: true, dockVerticalEnabled: false)
        XCTAssertTrue(dragOnly.hasAnyConflict)
        XCTAssertFalse(dragOnly.hasTrackpadSwipeConflict)
    }

    func testNativeTrackpadBackupRestoresExactTypesAndDeletesAbsentKeys() throws {
        let builtIn = NativeTrackpadGestures.trackpadDomains[0]
        let bluetooth = NativeTrackpadGestures.trackpadDomains[1]
        let backup = try XCTUnwrap(NativeTrackpadGestures.makeBackup { domain, key in
            if domain == builtIn && key == "TrackpadThreeFingerHorizSwipeGesture" { return NSNumber(value: true) }
            if domain == builtIn && key == "TrackpadFourFingerHorizSwipeGesture" { return "custom" }
            if domain == bluetooth && key == "TrackpadFourFingerVertSwipeGesture" { return NSNumber(value: 0) }
            return nil
        })

        XCTAssertEqual(backup["\(builtIn)/TrackpadThreeFingerVertSwipeGesture"], .absent)

        // Round-trip through atomic file persistence and verify exact plist types survive.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("grindow-backup-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let backupURL = tempDir.appendingPathComponent("native-gesture-backup.json")
        XCTAssertTrue(NativeTrackpadGestures.saveBackup(backup, to: backupURL))
        let decoded = try XCTUnwrap(NativeTrackpadGestures.loadBackup(from: backupURL))

        // Writing to an invalid destination (a regular file used as parent directory) returns false.
        let blockedURL = backupURL.appendingPathComponent("nested.json")
        XCTAssertFalse(NativeTrackpadGestures.saveBackup(backup, to: blockedURL))

        // Clearing an existing backup file removes it; clearing a missing file succeeds cleanly.
        XCTAssertTrue(NativeTrackpadGestures.clearBackup(at: backupURL))
        XCTAssertNil(NativeTrackpadGestures.loadBackup(from: backupURL))
        XCTAssertTrue(NativeTrackpadGestures.clearBackup(at: backupURL))

        var written: [String: Any] = [:]
        var deleted: Set<String> = []
        let ok = NativeTrackpadGestures.applyBackup(
            decoded,
            write: { d, k, v in written["\(d)/\(k)"] = v; return true },
            delete: { d, k in deleted.insert("\(d)/\(k)"); return true }
        )
        XCTAssertTrue(ok)

        let restoredBool = try XCTUnwrap(written["\(builtIn)/TrackpadThreeFingerHorizSwipeGesture"] as? NSNumber)
        XCTAssertEqual(CFGetTypeID(restoredBool), CFBooleanGetTypeID())
        XCTAssertTrue(restoredBool.boolValue)

        let restoredString = try XCTUnwrap(written["\(builtIn)/TrackpadFourFingerHorizSwipeGesture"] as? String)
        XCTAssertEqual(restoredString, "custom")

        let restoredInt = try XCTUnwrap(written["\(bluetooth)/TrackpadFourFingerVertSwipeGesture"] as? NSNumber)
        XCTAssertNotEqual(CFGetTypeID(restoredInt), CFBooleanGetTypeID())
        XCTAssertEqual(restoredInt.intValue, 0)

        XCTAssertEqual(deleted.count, NativeTrackpadGestures.trackpadDomains.count * NativeTrackpadGestures.managedKeys.count - 3)

        // An unserializable value causes makeBackup to return nil so setup aborts before mutating anything.
        XCTAssertNil(NativeTrackpadGestures.makeBackup { _, _ in NSObject() })

        // A failing write reports false so callers retain the backup.
        let failed = NativeTrackpadGestures.applyBackup(
            decoded,
            write: { _, _, _ in false },
            delete: { _, _ in true }
        )
        XCTAssertFalse(failed)
    }

    func testGridDoesNotLoseSpacesAndRoutesVerticalAndWrap() {
        let grid = SpaceGrid()
        grid.arrange(spaceIDs: [1, 2, 3, 4, 5, 6, 7], rows: 2, columns: 3)
        XCTAssertEqual(grid.rows, 3)
        XCTAssertEqual(grid.spaceID(at: GridPosition(row: 2, column: 0)), 7)
        XCTAssertEqual(grid.targetPosition(from: .init(row: 0, column: 1), direction: .down, edgeBehavior: .stop), .init(row: 1, column: 1))
        XCTAssertEqual(grid.targetPosition(from: .init(row: 0, column: 0), direction: .left, edgeBehavior: .wrap), .init(row: 0, column: 2))
        XCTAssertNil(grid.targetPosition(from: .init(row: 2, column: 0), direction: .right, edgeBehavior: .stop))
        grid.updateCurrentPosition(forSpaceID: 99)
        XCTAssertEqual(grid.currentPosition, .init(row: -1, column: -1))
    }

    func testSavedLayoutKeepsOrderAndReplacesRemovedOrDuplicateSpaces() {
        XCTAssertEqual(AppSettings.reconcile(saved: [3, 1, 0, 99, 1], liveIDs: [1, 2, 3, 4]), [3, 1, 2, 4])
        XCTAssertEqual(AppSettings.reconcile(saved: [99, 0], liveIDs: []), [])
        XCTAssertEqual(AppSettings.reconcile(saved: [], liveIDs: [8, 9]), [8, 9])
    }

    func testColumnChangeKeepsSpacesInTheirRowAndColumn() {
        // 2x3 with Space 6 dragged to row 1, column 0.
        let saved: [UInt64] = [1, 2, 3, 6, 4, 5]
        XCTAssertEqual(AppSettings.reflow(saved, from: 3, to: 4), [1, 2, 3, 0, 6, 4, 5, 0])
        XCTAssertEqual(AppSettings.reflow(AppSettings.reflow(saved, from: 3, to: 4), from: 4, to: 3), saved)
        // Shrinking drops the cut-off column; reconcile puts those Spaces back in empty cells.
        let narrowed = AppSettings.reflow(saved, from: 3, to: 2)
        XCTAssertEqual(narrowed, [1, 2, 6, 4])
        XCTAssertEqual(AppSettings.reconcile(saved: narrowed, liveIDs: [1, 2, 3, 4, 5, 6]), [1, 2, 6, 4, 3, 5])
        XCTAssertEqual(AppSettings.reflow([1, 2, 3, 4], from: 3, to: 3), [1, 2, 3, 4])
        XCTAssertEqual(AppSettings.reflow([1, 2, 3, 4], from: 3, to: 2), [1, 2, 4, 0])
    }

    @MainActor
    func testLongJumpIsOneBurstAndVerifiesFinalDestination() async {
        let backend = Backend()
        let worker = backend.worker()
        let finished = expectation(description: "finished")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [3])
        XCTAssertEqual(backend.current, 4)
        XCTAssertNil(worker.targetID)
    }

    @MainActor
    func testLeftwardJumpUsesOneNegativeBurst() async {
        let backend = Backend(); backend.current = 4
        let worker = backend.worker()
        let finished = expectation(description: "left")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 2, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [-2])
        XCTAssertEqual(backend.current, 2)
    }

    @MainActor
    func testIntermediateSpacesDoNotCauseAdditionalPosts() async {
        let backend = Backend(); backend.land = false
        // The first read after dispatch still reports the starting Space, then
        // the intermediate Spaces, then the destination. No per-hop dispatch.
        backend.observations = [1, 2, 3, 4]
        let worker = backend.worker()
        let finished = expectation(description: "intermediate")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [3])
        XCTAssertEqual(backend.current, 4)
    }

    @MainActor
    func testPartialLandingTimesOutWithoutRepostingBurst() async {
        let backend = Backend(); backend.land = false; backend.observations = [2]
        let worker = backend.worker()
        let finished = expectation(description: "timeout")
        worker.onFinish = { error in
            guard case SpaceSwitchCoordinator.Failure.timedOut? = error else { return XCTFail("Expected timeout") }
            finished.fulfill()
        }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [3])
        XCTAssertEqual(backend.current, 2)
    }

    @MainActor
    func testOvershootStopsWithoutCorrectiveGestures() async {
        let backend = Backend(); backend.land = false; backend.observations = [4]
        let worker = backend.worker()
        let finished = expectation(description: "overshoot")
        worker.onFinish = { error in
            guard case SpaceSwitchCoordinator.Failure.changed? = error else { return XCTFail("Expected unexpected landing") }
            finished.fulfill()
        }
        XCTAssertTrue(worker.request(target: 3, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [2])
    }

    @MainActor
    func testRetargetWaitsForOriginalBurstToLand() async {
        let backend = Backend(); backend.land = false
        let worker = backend.worker()
        let posted = expectation(description: "first burst posted")
        backend.onPost = { posted.fulfill() }
        let finished = expectation(description: "reverse completed")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        await fulfillment(of: [posted], timeout: 2)
        XCTAssertTrue(worker.request(target: 1, display: "A"))
        XCTAssertFalse(worker.request(target: 2, display: "B"))
        XCTAssertEqual(backend.posts, [3])
        backend.onPost = {}
        backend.current = 4
        backend.land = true
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [3, -3])
        XCTAssertEqual(backend.current, 1)
    }

    @MainActor
    func testPostFailureDoesNotAdvance() async {
        let backend = Backend()
        let worker = backend.worker()
        worker.post = { _, _, _ in throw SpaceSwitchCoordinator.Failure.postFailed }
        let finished = expectation(description: "post failed")
        worker.onFinish = { error in XCTAssertNotNil(error); finished.fulfill() }
        XCTAssertFalse(worker.request(target: 99, display: "A"))
        XCTAssertTrue(worker.request(target: 3, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.current, 1)
        XCTAssertNil(worker.targetID)
    }

    @MainActor
    func testSameDestinationDoesNotPost() async {
        let backend = Backend()
        let worker = backend.worker()
        let finished = expectation(description: "no-op")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 1, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertTrue(backend.posts.isEmpty)
    }

    @MainActor
    func testTopologyChangeAbortsRoute() async {
        let backend = Backend(); backend.removeAfterPost = true
        let worker = backend.worker()
        let finished = expectation(description: "changed")
        worker.onFinish = { error in XCTAssertNotNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [3])
    }

    @MainActor
    func testCancellationDoesNotPost() async {
        let backend = Backend()
        let worker = backend.worker()
        let finished = expectation(description: "cancelled")
        worker.onFinish = { _ in finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        worker.cancel()
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertTrue(backend.posts.isEmpty)
    }

    @MainActor
    func testRequestAfterCancelRunsOnceCancelledTaskEnds() async {
        let backend = Backend()
        let worker = backend.worker()
        // Only the replacement reports a finish; the cancelled task is superseded.
        let finished = expectation(description: "replacement finished")
        worker.onFinish = { error in XCTAssertNil(error); finished.fulfill() }
        XCTAssertTrue(worker.request(target: 4, display: "A"))
        worker.cancel()
        XCTAssertTrue(worker.request(target: 2, display: "A"))
        XCTAssertEqual(worker.targetID, 2)
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(backend.posts, [1])
        XCTAssertEqual(backend.current, 2)
        XCTAssertNil(worker.targetID)
    }
}

@MainActor
private final class Backend {
    var current: UInt64 = 1
    var ids: [UInt64] = [1, 2, 3, 4]
    var posts: [Int] = []
    var land = true
    var observations: [UInt64] = []
    var removeAfterPost = false
    var onPost: () -> Void = {}
    func worker() -> SpaceSwitchCoordinator {
        SpaceSwitchCoordinator(attempts: 20, pollNanoseconds: 1_000_000, snapshot: { display in
            if !self.posts.isEmpty, !self.observations.isEmpty { self.current = self.observations.removeFirst() }
            return DisplaySpaces(id: display, name: display, spaces: self.ids.enumerated().map { index, id in
                SpaceInfo(id: id, index: index, type: .desktop, displayUUID: display, label: "")
            }, currentSpaceID: self.current)
        }, post: { right, _, steps in
            self.posts.append(right ? steps : -steps)
            if self.land { self.current = right ? self.current + UInt64(steps) : self.current - UInt64(steps) }
            if self.removeAfterPost { self.ids.removeLast() }
            self.onPost()
        })
    }
}
