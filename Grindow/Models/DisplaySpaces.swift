import Foundation

struct SpaceInfo: Identifiable, Equatable {
    let id: UInt64
    let index: Int
    let type: SpaceType
    let displayUUID: String
    var label: String
    /// 1-based position among Spaces of the same type, so desktops are numbered
    /// the way Mission Control numbers them even when full-screen Spaces sit between.
    var number: Int = 0
    /// Detected app name(s) for full-screen Spaces (from `TileLayoutManager.TileSpaces`), if available.
    var appName: String? = nil

    enum SpaceType: Int {
        case desktop = 0, fullscreen = 4, unknown = -1
    }

    /// Compact label for small grid cells (popover and HUD).
    /// Prefers custom name (if provided), then short app name for full-screen Spaces,
    /// then Mission Control numbering (`1`, `2`, `⤢1`).
    func compactLabel(customName: String?) -> String {
        if let custom = customName, !custom.isEmpty {
            return String(custom.prefix(8))
        }
        if type == .fullscreen {
            if let app = appName, !app.isEmpty {
                return Self.abbreviateAppName(app)
            }
            return "⤢\(number)"
        }
        return "\(number)"
    }

    static func abbreviateAppName(_ name: String) -> String {
        // Strip parenthetical suffixes like "T3 Code (Nightly)" -> "T3 Code"
        let cleaned = name.replacingOccurrences(of: #"\s*\([^)]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? name : cleaned
        let words = base.split(whereSeparator: { $0.isWhitespace || $0 == "·" })
        if let first = words.first {
            // Keep short first word whole (e.g. "1Password", "Brave", "Xcode", "Safari")
            if first.count <= 9 {
                if first.count <= 2, words.count > 1 {
                    let combined = "\(first) \(words[1])"
                    return String(combined.prefix(9))
                }
                return String(first)
            }
            return String(first.prefix(8))
        }
        return String(base.prefix(8))
    }
}

struct DisplaySpaces: Identifiable, Equatable {
    let id: String
    let name: String
    let spaces: [SpaceInfo]
    let currentSpaceID: UInt64

    /// Extracts app name(s) from a full-screen Space's `TileLayoutManager.TileSpaces` entries.
    static func extractFullScreenAppName(from entry: [String: Any]) -> String? {
        guard let tileManager = entry["TileLayoutManager"] as? [String: Any],
              let tileSpaces = tileManager["TileSpaces"] as? [[String: Any]] else {
            return nil
        }
        var names: [String] = []
        for tile in tileSpaces {
            if let raw = (tile["appName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               !names.contains(raw) {
                names.append(raw)
            }
        }
        guard !names.isEmpty else { return nil }
        return names.joined(separator: " · ")
    }

    /// No global active-space fallback: another monitor's active Space is not ours.
    static func parse(_ roster: [[String: Any]], connected: [String: String], mainDisplayID: String) -> [DisplaySpaces] {
        roster.compactMap { display in
            guard let rawID = display["Display Identifier"] as? String else { return nil }
            let id = rawID == "Main" ? mainDisplayID : rawID
            guard let name = connected[id], let entries = display["Spaces"] as? [[String: Any]] else { return nil }
            var counts: [SpaceInfo.SpaceType: Int] = [:]
            let spaces = entries.compactMap { entry -> SpaceInfo? in
                guard let sid = (entry["ManagedSpaceID"] as? NSNumber ?? entry["id64"] as? NSNumber)?.uint64Value,
                      let rawType = entry["type"] as? Int, rawType == 0 || rawType == 4 else { return nil }
                let type = SpaceInfo.SpaceType(rawValue: rawType)!
                let appName = type == .fullscreen ? extractFullScreenAppName(from: entry) : nil
                return SpaceInfo(id: sid, index: 0, type: type, displayUUID: id, label: "", appName: appName)
            }.enumerated().map { index, space -> SpaceInfo in
                let number = (counts[space.type] ?? 0) + 1
                counts[space.type] = number
                let defaultLabel: String
                if space.type == .fullscreen {
                    defaultLabel = space.appName ?? "Full Screen \(number)"
                } else {
                    defaultLabel = "Desktop \(number)"
                }
                return SpaceInfo(
                    id: space.id,
                    index: index,
                    type: space.type,
                    displayUUID: id,
                    label: defaultLabel,
                    number: number,
                    appName: space.appName
                )
            }
            let current = display["Current Space"] as? [String: Any]
            let currentID = (current?["ManagedSpaceID"] as? NSNumber ?? current?["id64"] as? NSNumber)?.uint64Value ?? 0
            return DisplaySpaces(id: id, name: name, spaces: spaces, currentSpaceID: currentID)
        }
    }
}
