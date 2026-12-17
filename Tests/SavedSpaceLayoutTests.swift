import XCTest
@testable import GrindowCore

final class SavedSpaceLayoutTests: XCTestCase {
    private func preferences() throws -> UserDefaults {
        let suite = "Grindow.LayoutTests.\(UUID().uuidString)"
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { prefs.removePersistentDomain(forName: suite) }
        return prefs
    }

    /// Each row represents the live Mission Control strip, in native order.
    private func display(_ entries: [(UInt64, String, String?)], id: String = "A") -> DisplaySpaces {
        let spaces = entries.enumerated().map { index, entry in
            let (sid, uuid, app) = entry
            return SpaceInfo(id: sid, index: index, type: app == nil ? .desktop : .fullscreen,
                             displayUUID: id, label: app ?? "Desktop", appName: app, spaceUUID: uuid,
                             appBundleIDs: app.map { ["example.\($0)"] } ?? [])
        }
        return DisplaySpaces(id: id, name: "Screen", spaces: spaces, currentSpaceID: entries.first?.0 ?? 0)
    }

    private func grid(_ settings: AppSettings, _ roster: DisplaySpaces) -> [UInt64] {
        settings.layout(for: roster.id, liveIDs: roster.spaces.map(\.id))
    }

    func testRebootWithRecycledIDsAndFullScreenAppsReopeningOutOfOrder() throws {
        let defaults = try preferences()
        let before = display([(1, "desk", nil), (2, "a", "A"), (3, "b", "B"), (4, "c", "C"), (5, "d", "D")])
        let original = AppSettings(defaults: defaults)
        original.updateSpaces([before])
        original.saveLayout([[2, 1, 3], [4, 5, 0]], for: "A")
        original.setCustomName("Work", forSpaceID: 2)

        let after = AppSettings(defaults: defaults)
        after.updateSpaces([])
        let partial = display([(2, "desk", nil), (1, "d2", "D")])
        after.updateSpaces([partial])
        XCTAssertEqual(grid(after, partial), [0, 2, 0, 0, 1])
        XCTAssertNil(after.customName(forSpaceID: 2))
        let complete = display([(2, "desk", nil), (9, "b2", "B"), (8, "c2", "C"), (1, "d2", "D"), (5, "a2", "A")])
        after.updateSpaces([complete])
        XCTAssertEqual(grid(after, complete), [5, 2, 9, 8, 1])
        XCTAssertEqual(after.customName(forSpaceID: 5), "Work")
        after.setCustomName(nil, forSpaceID: 5)
        let relaunched = AppSettings(defaults: defaults)
        relaunched.updateSpaces([complete])
        XCTAssertEqual(grid(relaunched, complete), [5, 2, 9, 8, 1])
        XCTAssertNil(relaunched.customName(forSpaceID: 5))
    }

    func testExactMatchesBeforePositionFallbackAndNoDuplicateClaims() throws {
        let defaults = try preferences()
        let original = AppSettings(defaults: defaults)
        original.updateSpaces([display([(1, "a", nil), (2, "b", nil), (3, "c", "Web"), (4, "d", "Web")])])
        original.saveLayout([[3, 1, 0], [4, 2, 0]], for: "A")
        original.setCustomName("Second browser", forSpaceID: 4)
        let settings = AppSettings(defaults: defaults)
        let partial = display([(8, "b", nil), (7, "d", "Web")])
        settings.updateSpaces([partial])
        XCTAssertEqual(grid(settings, partial), [0, 0, 0, 7, 8])
        XCTAssertEqual(settings.customName(forSpaceID: 7), "Second browser")
        let complete = display([(8, "b", nil), (9, "new", nil), (7, "d", "Web"), (6, "new2", "Web")])
        settings.updateSpaces([complete])
        XCTAssertEqual(grid(settings, complete), [6, 9, 0, 7, 8])
    }

    func testAllUUIDsChangeWithMultipleDesktopsAndRepeatedApps() throws {
        let prefs = try preferences()
        let original = AppSettings(defaults: prefs)
        original.updateSpaces([display([(1, "a", nil), (2, "b", "Web"), (3, "c", nil), (4, "d", "Web")])])
        original.saveLayout([[4, 0, 3], [1, 2, 0]], for: "A")
        let after = AppSettings(defaults: prefs)
        let live = display([(9, "e", nil), (8, "f", nil), (7, "g", "Web"), (6, "h", "Web")])
        after.updateSpaces([live])
        XCTAssertEqual(grid(after, live), [6, 0, 8, 9, 7])
        after.gridColumns = 4
        XCTAssertEqual(grid(after, live), [6, 0, 8, 0, 9, 7])
    }

    func testRecreatedBrowserWindowsKeepTheirCellsAfterANativeReorder() throws {
        let prefs = try preferences()
        let original = AppSettings(defaults: prefs)
        original.updateSpaces([display([(1, "first", "Web"), (2, "second", "Web")])])
        original.saveLayout([[2, 0, 1]], for: "A")
        let rebooted = AppSettings(defaults: prefs)
        let restored = display([(3, "new-first", "Web"), (4, "new-second", "Web")])
        rebooted.updateSpaces([restored])
        XCTAssertEqual(grid(rebooted, restored), [4, 0, 3])
        let reordered = display([(4, "new-second", "Web"), (3, "new-first", "Web")])
        rebooted.updateSpaces([reordered])
        XCTAssertEqual(grid(rebooted, reordered), [4, 0, 3])
        let relaunched = AppSettings(defaults: prefs)
        relaunched.updateSpaces([reordered])
        XCTAssertEqual(grid(relaunched, reordered), [4, 0, 3])
    }

    func testDisconnectAndEditElsewhereDoNotForgetAnAbsentApp() throws {
        let prefs = try preferences()
        let a = display([(1, "one", nil), (2, "two", "Web"), (3, "three", "Chat")])
        let b = display([(4, "other", nil), (5, "extra", "Web")], id: "B")
        let original = AppSettings(defaults: prefs)
        original.updateSpaces([a, b])
        original.saveLayout([[3, 1, 2]], for: "A")
        original.saveLayout([[5, 0, 4]], for: "B")
        let partial = display([(1, "one", nil), (2, "two", "Web")])
        original.updateSpaces([partial])
        original.saveLayout([[0, 2, 1]], for: "A")
        let after = AppSettings(defaults: prefs)
        after.updateSpaces([b, a])
        XCTAssertEqual(grid(after, a), [3, 2, 1])
        XCTAssertEqual(grid(after, b), [5, 0, 4])
    }

    func testLegacyPreferencesUpgradeWhenRosterReadyAndResetRemovesSavedLayout() throws {
        let prefs = try preferences()
        prefs.set(try JSONEncoder().encode(["A": [2, 1]]), forKey: "displayLayouts")
        prefs.set(try JSONEncoder().encode(["A": 3]), forKey: "displayLayoutColumns")
        prefs.set(try JSONEncoder().encode(["2": "Notes"]), forKey: "spaceNames")
        let initial = AppSettings(defaults: prefs)
        initial.updateSpaces([display([(1, "d", nil)])])
        XCTAssertNil(prefs.data(forKey: "spaceLayoutsV2"))
        initial.updateSpaces([display([(1, "d", nil), (2, "e", "Editor")])])
        XCTAssertNotNil(prefs.data(forKey: "spaceLayoutsV2"))
        let live = display([(66, "d", nil), (85, "new", "Editor")])
        let after = AppSettings(defaults: prefs)
        after.updateSpaces([live])
        XCTAssertEqual(grid(after, live), [85, 66])
        XCTAssertEqual(after.customName(forSpaceID: 85), "Notes")
        after.resetToDefaults()
        let reset = AppSettings(defaults: prefs)
        reset.updateSpaces([live])
        XCTAssertEqual(grid(reset, live), [66, 85])
        XCTAssertNil(reset.customName(forSpaceID: 85))
    }

    func testRosterUsesBundlesIncludingSplitViewAcrossRenamesAndTileOrderChanges() throws {
        func parse(_ id: Int, _ tiles: [Int]) throws -> DisplaySpaces {
            let space: [String: Any] = [
                "id64": id, "type": 4, "uuid": "uuid-\(id)",
                "TileLayoutManager": ["TileSpaces": tiles.map { ["pid": $0] }]
            ]
            return try XCTUnwrap(DisplaySpaces.parse(
                [["Display Identifier": "A", "Spaces": [space]]], connected: ["A": "Built-in"], mainDisplayID: "A",
                resolveBundleID: { "example.\($0)" }, resolveAppName: { _ in "App \(id)" }
            ).first)
        }
        let before = try parse(1, [12, 13])
        XCTAssertEqual(before.spaces.first?.spaceUUID, "UUID-1")
        let layout = SavedSpaceLayout(columns: 3, ids: [0, 1], spaces: before.spaces, names: [:])
        XCTAssertEqual(layout.resolve(try parse(6, [13, 12]).spaces).ids, [0, 6])
        XCTAssertEqual(layout.resolve(try parse(7, [13]).spaces).ids, [0, 0])
    }
}
