import Foundation

/// Stored separately for each display. Only the resolved grid uses numeric
/// Space IDs, which macOS can recycle for unrelated Spaces after a reboot.
struct SavedSpaceLayout: Codable, Equatable {
    struct Cell: Codable, Equatable {
        var uuid: String?
        let isDesktop: Bool
        let bundleIDs: [String]
        let appName: String?
        /// Position among regular desktops or among windows of the same app
        /// in the native strip, independent of the user's grid order.
        var occurrence: Int
        var customName: String?

        func sameGroup(as other: Cell) -> Bool {
            guard isDesktop == other.isDesktop else { return false }
            if isDesktop { return true }
            if !bundleIDs.isEmpty && !other.bundleIDs.isEmpty { return bundleIDs == other.bundleIDs }
            return appName != nil && appName == other.appName
        }
    }

    struct Match {
        var ids: [UInt64]
        var names: [UInt64: String]
    }

    let columns: Int
    var cells: [Cell?]

    private static func descriptors(_ spaces: [SpaceInfo]) -> [(id: UInt64, cell: Cell)] {
        var result: [(id: UInt64, cell: Cell)] = []
        for space in spaces {
            var cell = Cell(uuid: space.spaceUUID, isDesktop: space.type == .desktop,
                            bundleIDs: space.appBundleIDs, appName: space.appName,
                            occurrence: 0, customName: nil)
            cell.occurrence = result.filter { cell.sameGroup(as: $0.cell) }.count
            result.append((space.id, cell))
        }
        return result
    }

    init(columns: Int, ids: [UInt64], spaces: [SpaceInfo], names: [UInt64: String]) {
        self.columns = columns
        let live = Self.descriptors(spaces)
        cells = ids.map { id in
            guard id != 0, var cell = live.first(where: { $0.id == id })?.cell else { return nil }
            cell.customName = names[id]
            return cell
        }
    }

    /// An edit elsewhere shouldn't forget a closed app. A deliberate drop
    /// into its old cell, or Auto-Arrange, takes precedence.
    mutating func keepMissingCells(from previous: Self, match: Match) {
        for i in previous.cells.indices where match.ids[i] == 0 && previous.cells[i] != nil {
            let col = i % previous.columns
            guard col < columns else { continue }
            let target = i / previous.columns * columns + col
            if target >= cells.count {
                cells += Array(repeating: nil, count: target + 1 - cells.count)
            }
            if cells[target] == nil { cells[target] = previous.cells[i] }
        }
    }

    /// Resolve every exact match before using weaker evidence. An earlier
    /// missing window must never take a later window's exact UUID match.
    func resolve(_ spaces: [SpaceInfo]) -> Match {
        var remaining = Self.descriptors(spaces)
        var match = Match(ids: Array(repeating: 0, count: cells.count), names: [:])
        func assign(where matches: (Cell, Cell) -> Bool) {
            for index in cells.indices where match.ids[index] == 0 {
                guard let saved = cells[index],
                      let next = remaining.firstIndex(where: { matches(saved, $0.cell) }) else { continue }
                let (id, _) = remaining.remove(at: next)
                match.ids[index] = id
                match.names[id] = saved.customName
            }
        }
        assign { $0.isDesktop == $1.isDesktop && $0.uuid != nil && $0.uuid == $1.uuid }
        assign { $0.occurrence == $1.occurrence && $0.sameGroup(as: $1) }
        // An exact match can shift a sibling's native position. Claim any
        // remaining siblings only after all ordinal matches have been made.
        assign { $0.sameGroup(as: $1) }
        return match
    }

    /// Once a group has reopened, remember its new UUIDs. Otherwise a
    /// subsequent Mission Control reorder would swap same-app windows.
    /// Never bind an ambiguous partial group or move any saved cell.
    mutating func refreshUUIDs(using match: Match, spaces: [SpaceInfo]) {
        let missing = cells.indices.compactMap { match.ids[$0] == 0 ? cells[$0] : nil }
        for index in cells.indices {
            guard let cell = cells[index],
                  let current = spaces.first(where: { $0.id == match.ids[index] }),
                  let uuid = current.spaceUUID, uuid != cell.uuid,
                  !missing.contains(where: cell.sameGroup) else { continue }
            cells[index]?.uuid = uuid
        }
    }
}
