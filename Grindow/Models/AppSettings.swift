import Foundation
import ServiceManagement
import SwiftUI

enum TransitionSpeed: String, CaseIterable {
    case instant, quick, smooth
    var rampNanoseconds: UInt64 { self == .smooth ? 60_000_000 : 30_000_000 }
}

/// Modifier key presets for global arrow-key grid navigation (Carbon hotkeys).
enum HotkeyModifierPreset: String, CaseIterable, Identifiable {
    case controlOption = "controlOption"
    case controlShift = "controlShift"
    case optionShift = "optionShift"
    case controlOptionShift = "controlOptionShift"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .controlOption: return "⌃⌥ + Arrow Keys"
        case .controlShift: return "⌃⇧ + Arrow Keys"
        case .optionShift: return "⌥⇧ + Arrow Keys"
        case .controlOptionShift: return "⌃⌥⇧ + Arrow Keys"
        }
    }

    var shortLabel: String {
        switch self {
        case .controlOption: return "⌃⌥↑↓←→"
        case .controlShift: return "⌃⇧↑↓←→"
        case .optionShift: return "⌥⇧↑↓←→"
        case .controlOptionShift: return "⌃⌥⇧↑↓←→"
        }
    }
}

/// Persisted user preferences for Grindow.
class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var transitionSpeed: TransitionSpeed = .instant {
        didSet { defaults.set(transitionSpeed.rawValue, forKey: "transitionSpeed") }
    }
    @Published var displayLayouts: [String: [UInt64]] = [:] {
        didSet { defaults.set(try? JSONEncoder().encode(displayLayouts), forKey: "displayLayouts") }
    }

    /// Column count each display's saved layout was arranged with, so a later
    /// column change keeps every Space in its row and column.
    @Published var displayLayoutColumns: [String: Int] = [:] {
        didSet { defaults.set(try? JSONEncoder().encode(displayLayoutColumns), forKey: "displayLayoutColumns") }
    }

    func layout(for display: String, liveIDs: [UInt64]) -> [UInt64] {
        let legacy: [UInt64] = gridLayout.filter { $0 == 0 || liveIDs.contains($0) }
        var saved: [UInt64] = displayLayouts[display] ?? legacy
        if let savedColumns = displayLayoutColumns[display] {
            saved = Self.reflow(saved, from: savedColumns, to: gridColumns)
        }
        return Self.reconcile(saved: saved, liveIDs: liveIDs)
    }

    func saveLayout(_ grid: [[UInt64]], for display: String) {
        displayLayoutColumns[display] = grid.first?.count ?? gridColumns
        displayLayouts[display] = grid.flatMap { $0 }
    }

    /// Re-cuts a row-major layout for a new column count, keeping each Space at
    /// the same row and column. Spaces in columns that no longer exist are
    /// dropped here; `reconcile` puts them back in the first empty cell.
    static func reflow(_ layout: [UInt64], from oldColumns: Int, to newColumns: Int) -> [UInt64] {
        guard oldColumns > 0, newColumns > 0, oldColumns != newColumns else { return layout }
        return stride(from: 0, to: layout.count, by: oldColumns).flatMap { start -> [UInt64] in
            let row = layout[start..<min(start + oldColumns, layout.count)].prefix(newColumns)
            return Array(row) + Array(repeating: 0, count: newColumns - row.count)
        }
    }

    static func reconcile(saved: [UInt64], liveIDs: [UInt64]) -> [UInt64] {
        var seen = Set<UInt64>()
        var result = saved.map { id -> UInt64 in
            guard id != 0, liveIDs.contains(id), seen.insert(id).inserted else { return 0 }
            return id
        }
        for id in liveIDs where !seen.contains(id) {
            if let empty = result.firstIndex(of: 0) { result[empty] = id }
            else { result.append(id) }
        }
        while result.last == 0 { result.removeLast() }
        return result
    }

    private let defaults = UserDefaults.standard
    private var isSyncingLaunchAtLogin = true

    @Published private(set) var launchAtLoginStatusNote: String?

    private enum Keys {
        static let edgeBehavior = "edgeBehavior"
        static let gridRows = "gridRows"
        static let gridColumns = "gridColumns"
        static let gridLayout = "gridLayout"
        static let isEnabled = "isEnabled"
        static let launchAtLogin = "launchAtLogin"
        static let showBounceAnimation = "showBounceAnimation"
        static let invertSwipes = "invertSwipes"
        static let showSwipeGrid = "showSwipeGrid"
        static let showGridOnAllSpaceChanges = "showGridOnAllSpaceChanges"
        static let stayOnEmptyDesktops = "stayOnEmptyDesktops"
        static let hotkeysEnabled = "hotkeysEnabled"
        static let hotkeyModifiers = "hotkeyModifiers"
        static let spaceNames = "spaceNames"
        static let hasShownFirstRunGuide = "hasShownFirstRunGuide"
    }

    @Published var edgeBehavior: EdgeBehavior {
        didSet { defaults.set(edgeBehavior.rawValue, forKey: Keys.edgeBehavior) }
    }

    @Published var gridRows: Int {
        didSet { defaults.set(gridRows, forKey: Keys.gridRows) }
    }

    @Published var gridColumns: Int {
        didSet { defaults.set(gridColumns, forKey: Keys.gridColumns) }
    }

    /// Serialized grid layout: flat array of space IDs in row-major order.
    @Published var gridLayout: [UInt64] {
        didSet {
            let data = try? JSONEncoder().encode(gridLayout)
            defaults.set(data, forKey: Keys.gridLayout)
        }
    }

    @Published var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Keys.isEnabled) }
    }

    @Published var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            guard !isSyncingLaunchAtLogin else { return }
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    @Published var showBounceAnimation: Bool {
        didSet { defaults.set(showBounceAnimation, forKey: Keys.showBounceAnimation) }
    }

    @Published var invertSwipes: Bool {
        didSet { defaults.set(invertSwipes, forKey: Keys.invertSwipes) }
    }

    @Published var showSwipeGrid: Bool {
        didSet { defaults.set(showSwipeGrid, forKey: Keys.showSwipeGrid) }
    }

    @Published var showGridOnAllSpaceChanges: Bool {
        didSet { defaults.set(showGridOnAllSpaceChanges, forKey: Keys.showGridOnAllSpaceChanges) }
    }

    /// Keeps macOS from yanking focus back to another Space when landing on an empty desktop.
    @Published var stayOnEmptyDesktops: Bool {
        didSet { defaults.set(stayOnEmptyDesktops, forKey: Keys.stayOnEmptyDesktops) }
    }

    @Published var hotkeysEnabled: Bool {
        didSet { defaults.set(hotkeysEnabled, forKey: Keys.hotkeysEnabled) }
    }

    @Published var hotkeyModifiers: HotkeyModifierPreset {
        didSet { defaults.set(hotkeyModifiers.rawValue, forKey: Keys.hotkeyModifiers) }
    }

    @Published var hasShownFirstRunGuide: Bool {
        didSet { defaults.set(hasShownFirstRunGuide, forKey: Keys.hasShownFirstRunGuide) }
    }

    /// Custom user-assigned names per space. Keys are space IDs as strings
    /// (JSON-friendly); empty / missing entries fall back to the auto label.
    @Published var spaceNames: [String: String] {
        didSet {
            let data = try? JSONEncoder().encode(spaceNames)
            defaults.set(data, forKey: Keys.spaceNames)
        }
    }

    private init() {
        let edgeRaw = defaults.string(forKey: Keys.edgeBehavior) ?? EdgeBehavior.stop.rawValue
        self.edgeBehavior = EdgeBehavior(rawValue: edgeRaw) ?? .stop
        self.gridRows = defaults.object(forKey: Keys.gridRows) as? Int ?? 2
        self.gridColumns = defaults.object(forKey: Keys.gridColumns) as? Int ?? 3
        self.isEnabled = defaults.object(forKey: Keys.isEnabled) as? Bool ?? true
        self.launchAtLogin = Self.initialLaunchAtLogin(defaults: defaults).enabled
        self.launchAtLoginStatusNote = Self.initialLaunchAtLogin(defaults: defaults).note
        self.showBounceAnimation = defaults.object(forKey: Keys.showBounceAnimation) as? Bool ?? true
        self.invertSwipes = defaults.object(forKey: Keys.invertSwipes) as? Bool ?? true
        self.showSwipeGrid = defaults.object(forKey: Keys.showSwipeGrid) as? Bool ?? true
        self.showGridOnAllSpaceChanges = defaults.object(forKey: Keys.showGridOnAllSpaceChanges) as? Bool ?? true
        self.stayOnEmptyDesktops = defaults.object(forKey: Keys.stayOnEmptyDesktops) as? Bool ?? true
        self.hotkeysEnabled = defaults.object(forKey: Keys.hotkeysEnabled) as? Bool ?? true
        self.hotkeyModifiers = HotkeyModifierPreset(rawValue: defaults.string(forKey: Keys.hotkeyModifiers) ?? "") ?? .controlOption
        self.hasShownFirstRunGuide = defaults.object(forKey: Keys.hasShownFirstRunGuide) as? Bool ?? false

        if let data = defaults.data(forKey: Keys.gridLayout),
           let layout = try? JSONDecoder().decode([UInt64].self, from: data) {
            self.gridLayout = layout
        } else {
            self.gridLayout = []
        }

        if let data = defaults.data(forKey: Keys.spaceNames),
           let names = try? JSONDecoder().decode([String: String].self, from: data) {
            self.spaceNames = names
        } else {
            self.spaceNames = [:]
        }
        transitionSpeed = TransitionSpeed(rawValue: defaults.string(forKey: "transitionSpeed") ?? "") ?? .instant
        if let data = defaults.data(forKey: "displayLayouts"),
           let layouts = try? JSONDecoder().decode([String: [UInt64]].self, from: data) { displayLayouts = layouts }
        if let data = defaults.data(forKey: "displayLayoutColumns"),
           let columns = try? JSONDecoder().decode([String: Int].self, from: data) { displayLayoutColumns = columns }

        isSyncingLaunchAtLogin = false
    }

    func resetToDefaults() {
        displayLayouts = [:]
        displayLayoutColumns = [:]
        transitionSpeed = .instant
        edgeBehavior = .stop
        gridRows = 2
        gridColumns = 3
        isEnabled = true
        launchAtLogin = false
        showBounceAnimation = true
        invertSwipes = true
        showSwipeGrid = true
        showGridOnAllSpaceChanges = true
        stayOnEmptyDesktops = true
        hotkeysEnabled = true
        hotkeyModifiers = .controlOption
        hasShownFirstRunGuide = false
        gridLayout = []
        spaceNames = [:]
    }

    // MARK: - Launch at Login (SMAppService)

    private static var isRunningAsAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
    }

    private static func initialLaunchAtLogin(defaults: UserDefaults) -> (enabled: Bool, note: String?) {
        guard isRunningAsAppBundle else {
            return (defaults.object(forKey: Keys.launchAtLogin) as? Bool ?? false, nil)
        }
        switch SMAppService.mainApp.status {
        case .enabled:
            return (true, nil)
        case .requiresApproval:
            return (true, "Approval required in System Settings › General › Login Items.")
        case .notRegistered, .notFound:
            return (false, nil)
        @unknown default:
            return (false, nil)
        }
    }

    func refreshLaunchAtLoginStatus() {
        let live = Self.initialLaunchAtLogin(defaults: defaults)
        isSyncingLaunchAtLogin = true
        launchAtLogin = live.enabled
        launchAtLoginStatusNote = live.note
        isSyncingLaunchAtLogin = false
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        guard Self.isRunningAsAppBundle else { return }
        var failureNote: String?
        do {
            let status = SMAppService.mainApp.status
            if enabled {
                if status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else {
                // Unregister both active and pending-approval registrations.
                if status == .enabled || status == .requiresApproval {
                    try SMAppService.mainApp.unregister()
                }
            }
        } catch {
            failureNote = error.localizedDescription
        }

        let live = Self.initialLaunchAtLogin(defaults: defaults)
        isSyncingLaunchAtLogin = true
        launchAtLogin = live.enabled
        launchAtLoginStatusNote = failureNote ?? live.note
        isSyncingLaunchAtLogin = false
    }

    // MARK: - Per-space names

    func customName(forSpaceID id: UInt64) -> String? {
        let raw = spaceNames[String(id)]?.trimmingCharacters(in: .whitespaces)
        return (raw?.isEmpty == false) ? raw : nil
    }

    func setCustomName(_ name: String?, forSpaceID id: UInt64) {
        let trimmed = name?.trimmingCharacters(in: .whitespaces) ?? ""
        if trimmed.isEmpty {
            spaceNames.removeValue(forKey: String(id))
        } else {
            spaceNames[String(id)] = trimmed
        }
    }
}
