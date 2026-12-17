import AppKit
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
    /// The WindowServer's numeric ID is only useful in the current login.
    var spaceUUID: String? = nil
    var appBundleIDs: [String] = []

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

    /// Extracts app name(s) from a full-screen Space's `TileLayoutManager.TileSpaces` entries,
    /// falling back to `NSRunningApplication(processIdentifier:)` on tile/space `pid` when
    /// macOS omits `appName` (e.g. without Screen Recording permission).
    static func extractFullScreenAppName(
        from entry: [String: Any],
        resolveAppName: (pid_t) -> String? = { pid in
            NSRunningApplication(processIdentifier: pid)?.localizedName
        }
    ) -> String? {
        var names: [String] = []
        func appendName(_ raw: String?) {
            guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !names.contains(trimmed) else { return }
            names.append(trimmed)
        }

        if let tileManager = entry["TileLayoutManager"] as? [String: Any],
           let tileSpaces = tileManager["TileSpaces"] as? [[String: Any]] {
            for tile in tileSpaces {
                if let appName = tile["appName"] as? String, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    appendName(appName)
                } else if let pid = (tile["pid"] as? NSNumber)?.int32Value, pid > 0 {
                    appendName(resolveAppName(pid))
                }
            }
        }

        if names.isEmpty, let pid = (entry["pid"] as? NSNumber)?.int32Value, pid > 0 {
            appendName(resolveAppName(pid))
        }

        guard !names.isEmpty else { return nil }
        return names.joined(separator: " · ")
    }

    /// No global active-space fallback: another monitor's active Space is not ours.
    static func parse(
        _ roster: [[String: Any]],
        connected: [String: String],
        mainDisplayID: String,
        resolveBundleID: ((pid_t) -> String?)? = nil,
        resolveAppName: (pid_t) -> String? = { pid in
            NSRunningApplication(processIdentifier: pid)?.localizedName
        }
    ) -> [DisplaySpaces] {
        roster.compactMap { display in
            guard let rawID = display["Display Identifier"] as? String else { return nil }
            let id = rawID == "Main" ? mainDisplayID : rawID
            guard let name = connected[id], let entries = display["Spaces"] as? [[String: Any]] else { return nil }
            var counts: [SpaceInfo.SpaceType: Int] = [:]
            var spaces: [SpaceInfo] = []
            for entry in entries {
                guard let sid = (entry["ManagedSpaceID"] as? NSNumber ?? entry["id64"] as? NSNumber)?.uint64Value,
                      sid != 0, let rawType = entry["type"] as? Int, rawType == 0 || rawType == 4 else { continue }
                let type = SpaceInfo.SpaceType(rawValue: rawType)!
                let appName = type == .fullscreen
                    ? extractFullScreenAppName(from: entry, resolveAppName: resolveAppName)
                    : nil
                var bundles: [String] = []
                if type == .fullscreen, let resolveBundleID {
                    let manager = entry["TileLayoutManager"] as? [String: Any]
                    let tiles = manager?["TileSpaces"] as? [[String: Any]] ?? []
                    func bundle(_ item: [String: Any]) -> String? {
                        guard let pid = (item["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
                        return resolveBundleID(pid)
                    }
                    // Never mistake one half of a Split View for a standalone app.
                    bundles = tiles.compactMap(bundle).sorted()
                    if bundles.count != tiles.count { bundles = [] }
                    if tiles.count <= 1, bundles.isEmpty, let owner = bundle(entry) { bundles = [owner] }
                }
                let number = (counts[type] ?? 0) + 1
                counts[type] = number
                spaces.append(SpaceInfo(
                    id: sid,
                    index: spaces.count,
                    type: type,
                    displayUUID: id,
                    label: type == .fullscreen ? appName ?? "Full Screen \(number)" : "Desktop \(number)",
                    number: number,
                    appName: appName,
                    spaceUUID: (entry["uuid"] as? String).flatMap { $0.isEmpty ? nil : $0.uppercased() },
                    appBundleIDs: bundles
                ))
            }
            let current = display["Current Space"] as? [String: Any]
            let currentID = (current?["ManagedSpaceID"] as? NSNumber ?? current?["id64"] as? NSNumber)?.uint64Value ?? 0
            return DisplaySpaces(id: id, name: name, spaces: spaces, currentSpaceID: currentID)
        }
    }
}
