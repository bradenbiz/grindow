import Foundation

/// Reads macOS's trackpad and Dock preferences to detect conflicts with
/// Grindow's three-finger swipes, and optionally moves macOS's built-in
/// three-finger gestures to four fingers (with lossless, type-preserving backup/restore).
///
/// Preference semantics observed across macOS 13–26 (matching Glide and OpenGestures):
/// - `TrackpadThreeFingerHorizSwipeGesture`: 0 = off, 1 = swipe between pages, 2 = swipe between full-screen apps
/// - `TrackpadThreeFingerVertSwipeGesture`: 0 = off, 2 = Mission Control / App Exposé
/// - `TrackpadThreeFingerDrag`: 0 = off, 1 = on (Accessibility > Pointer Control)
/// - `com.apple.dock`: `showMissionControlGestureEnabled`, `showAppExposeGestureEnabled` (bools)
enum NativeTrackpadGestures {
    /// Built-in trackpad first, then Magic Trackpad; System Settings writes both.
    static let trackpadDomains = [
        "com.apple.AppleMultitouchTrackpad",
        "com.apple.driver.AppleBluetoothMultitouch.trackpad"
    ]
    private static let dockDomain = "com.apple.dock"
    private static let backupKey = "nativeGestureBackupsV3"
    private static let legacyV2BackupKey = "nativeGestureBackupsV2"
    private static let legacyBackupKey = "nativeGestureBackups"
    /// Serializes all setup/restore writes so concurrent button taps cannot race.
    private static let workQueue = DispatchQueue(label: "com.grindow.nativeGestures")
    private static let statusCacheLock = NSLock()
    private static var statusCache: (status: Status, at: TimeInterval)?

    static let managedKeys = [
        "TrackpadThreeFingerHorizSwipeGesture",
        "TrackpadThreeFingerVertSwipeGesture",
        "TrackpadFourFingerHorizSwipeGesture",
        "TrackpadFourFingerVertSwipeGesture"
    ]

    /// Shared observable state across MenuBarView, SettingsView, and onboarding so
    /// setup and restore operations never overlap and partial failures are surfaced.
    @MainActor
    final class Coordinator: ObservableObject {
        static let shared = Coordinator()

        @Published private(set) var isUpdating = false
        @Published private(set) var status = NativeTrackpadGestures.currentStatus()
        @Published private(set) var hasBackup = NativeTrackpadGestures.hasBackup
        @Published private(set) var lastError: String?

        private init() {}

        func refresh() {
            NativeTrackpadGestures.invalidateStatusCache()
            status = NativeTrackpadGestures.currentStatus()
            hasBackup = NativeTrackpadGestures.hasBackup
        }

        func moveNativeGesturesToFourFingers(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
            guard !isUpdating else { return }
            isUpdating = true
            lastError = nil
            NativeTrackpadGestures.moveNativeGesturesToFourFingers { [weak self] ok in
                guard let self else { return }
                self.isUpdating = false
                self.refresh()
                self.lastError = ok ? nil : "Some macOS trackpad preferences could not be updated. Open Trackpad Settings to adjust manually."
                completion(ok)
            }
        }

        func restoreOriginalNativeGestures(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
            guard !isUpdating else { return }
            isUpdating = true
            lastError = nil
            NativeTrackpadGestures.restoreOriginalNativeGestures { [weak self] ok in
                guard let self else { return }
                self.isUpdating = false
                self.refresh()
                self.lastError = ok ? nil : "Could not restore all original trackpad preferences. Your backup was kept so you can retry."
                completion(ok)
            }
        }
    }

    /// Type-preserving snapshot of one preference key's original state before
    /// Grindow modified it (binary-plist encoded so Bool, Int, String, etc. stay exact).
    enum BackupEntry: Codable, Equatable {
        case plist(Data)
        case absent

        static func encode(_ propertyListValue: Any) -> BackupEntry? {
            let wrapped = [propertyListValue]
            guard PropertyListSerialization.propertyList(wrapped, isValidFor: .binary),
                  let data = try? PropertyListSerialization.data(
                      fromPropertyList: wrapped,
                      format: .binary,
                      options: 0
                  ) else {
                return nil
            }
            return .plist(data)
        }

        func decodePropertyListValue() -> Any? {
            switch self {
            case .absent:
                return nil
            case .plist(let data):
                guard let array = try? PropertyListSerialization.propertyList(
                    from: data,
                    options: [],
                    format: nil
                ) as? [Any], let first = array.first else {
                    return nil
                }
                return first
            }
        }
    }

    struct Status: Equatable {
        /// Raw value of `TrackpadThreeFingerHorizSwipeGesture` (0=off, 1=pages, 2=full-screen apps).
        let horizontalMode: Int
        /// Raw value of `TrackpadThreeFingerVertSwipeGesture` (0=off, 2=Mission Control/Exposé).
        let verticalMode: Int
        /// True when Accessibility Three-Finger Drag is enabled.
        let threeFingerDrag: Bool
        /// True when Mission Control or App Exposé gesture is enabled in `com.apple.dock`.
        let dockVerticalEnabled: Bool

        var claimsHorizontalDockSwipe: Bool { horizontalMode == 2 }
        var claimsHorizontalPageSwipe: Bool { horizontalMode == 1 }
        var claimsHorizontalSwipes: Bool { horizontalMode != 0 }
        var claimsVerticalSwipes: Bool { verticalMode != 0 && dockVerticalEnabled }

        var hasAnyConflict: Bool {
            claimsHorizontalSwipes || claimsVerticalSwipes || threeFingerDrag
        }

        var hasTrackpadSwipeConflict: Bool {
            claimsHorizontalSwipes || claimsVerticalSwipes
        }
    }

    /// Reads the live macOS trackpad and Dock gesture configuration and updates the short-lived cache.
    static func currentStatus() -> Status {
        let horiz = maxTrackpadValue(for: "TrackpadThreeFingerHorizSwipeGesture", defaultValue: 2)
        let vert = maxTrackpadValue(for: "TrackpadThreeFingerVertSwipeGesture", defaultValue: 2)
        let drag = maxTrackpadValue(for: "TrackpadThreeFingerDrag", defaultValue: 0) != 0
        let missionControl = dockBool(for: "showMissionControlGestureEnabled", defaultValue: true)
        let appExpose = dockBool(for: "showAppExposeGestureEnabled", defaultValue: false)
        let result = Status(
            horizontalMode: horiz,
            verticalMode: vert,
            threeFingerDrag: drag,
            dockVerticalEnabled: missionControl || appExpose
        )
        let now = ProcessInfo.processInfo.systemUptime
        statusCacheLock.lock()
        statusCache = (result, now)
        statusCacheLock.unlock()
        return result
    }

    /// Returns a short-lived cached snapshot to avoid 8 synchronous `cfprefsd` IPCs
    /// inside the trackpad event tap on every swipe. Still refreshes automatically
    /// within `maxAge` (1s) so System Settings / `defaults write` changes apply live.
    static func cachedStatus(maxAge: TimeInterval = 1.0) -> Status {
        let now = ProcessInfo.processInfo.systemUptime
        statusCacheLock.lock()
        let cached = statusCache
        statusCacheLock.unlock()
        if let cached, now >= cached.at, (now - cached.at) <= maxAge {
            return cached.status
        }
        return currentStatus()
    }

    static func invalidateStatusCache() {
        statusCacheLock.lock()
        statusCache = nil
        statusCacheLock.unlock()
    }

    /// "Swipe between full-screen apps" (or pages) is set to three fingers.
    static var claimsHorizontalSwipes: Bool { currentStatus().claimsHorizontalSwipes }

    /// "Swipe between full-screen apps" specifically uses a Dock swipe (mode 2).
    static var claimsHorizontalDockSwipe: Bool { currentStatus().claimsHorizontalDockSwipe }

    /// Mission Control / App Exposé are set to three fingers.
    static var claimsVerticalSwipes: Bool { currentStatus().claimsVerticalSwipes }

    /// Accessibility Three-Finger Drag is enabled.
    static var threeFingerDragEnabled: Bool { currentStatus().threeFingerDrag }

    static func claims(_ direction: SwipeDirection) -> Bool {
        let status = currentStatus()
        switch direction {
        case .left, .right: return status.claimsHorizontalSwipes
        case .up, .down: return status.claimsVerticalSwipes
        }
    }

    /// True if Grindow previously saved a snapshot before moving macOS gestures to 4 fingers.
    static var hasBackup: Bool {
        loadBackup() != nil
    }

    /// Builds a lossless, type-preserving snapshot recording every key's exact plist value or absence.
    /// Returns `nil` if an existing value cannot be serialized as a property list.
    static func makeBackup(read: (String, String) -> Any?) -> [String: BackupEntry]? {
        var snapshot: [String: BackupEntry] = [:]
        for domain in trackpadDomains {
            for key in managedKeys {
                let id = "\(domain)/\(key)"
                if let value = read(domain, key) {
                    guard let entry = BackupEntry.encode(value) else { return nil }
                    snapshot[id] = entry
                } else {
                    snapshot[id] = .absent
                }
            }
        }
        return snapshot
    }

    /// Restores every entry in `backup` with its exact original plist type (or removes absent keys),
    /// returning `true` only if every write/delete succeeded.
    @discardableResult
    static func applyBackup(
        _ backup: [String: BackupEntry],
        write: (String, String, Any) -> Bool,
        delete: (String, String) -> Bool
    ) -> Bool {
        var allSucceeded = true
        for domain in trackpadDomains {
            for key in managedKeys {
                let id = "\(domain)/\(key)"
                guard let entry = backup[id] else { continue }
                switch entry {
                case .plist:
                    guard let value = entry.decodePropertyListValue() else {
                        allSucceeded = false
                        continue
                    }
                    if !write(domain, key, value) { allSucceeded = false }
                case .absent:
                    if !delete(domain, key) { allSucceeded = false }
                }
            }
        }
        return allSucceeded
    }

    /// Moves macOS's built-in 3-finger Space switching / Mission Control / App Exposé
    /// gestures to 4 fingers so 3-finger swipes belong exclusively to Grindow while
    /// 4-finger Mission Control and App Exposé continue to work natively.
    static func moveNativeGesturesToFourFingers(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
        workQueue.async {
            if loadBackup() == nil {
                guard let snapshot = makeBackup(read: { domain, key in
                    readExactUserDomainValue(domain: domain, key: key)
                }), saveBackup(snapshot) else {
                    Task { @MainActor in completion(false) }
                    return
                }
            }

            var allSucceeded = true
            for domain in trackpadDomains {
                if !writeExactUserDomainValue(domain: domain, key: "TrackpadThreeFingerHorizSwipeGesture", value: NSNumber(value: 0)) { allSucceeded = false }
                if !writeExactUserDomainValue(domain: domain, key: "TrackpadThreeFingerVertSwipeGesture", value: NSNumber(value: 0)) { allSucceeded = false }
                if !writeExactUserDomainValue(domain: domain, key: "TrackpadFourFingerHorizSwipeGesture", value: NSNumber(value: 2)) { allSucceeded = false }
                if !writeExactUserDomainValue(domain: domain, key: "TrackpadFourFingerVertSwipeGesture", value: NSNumber(value: 2)) { allSucceeded = false }
            }
            if !activateTrackpadSettings() { allSucceeded = false }
            restartDock()
            Task { @MainActor in completion(allSucceeded) }
        }
    }

    /// Restores the exact trackpad gesture values and types (deleting originally-absent keys)
    /// snapshotted before `moveNativeGesturesToFourFingers()`, then restarts the Dock.
    /// Retains the backup if any restoration step fails.
    static func restoreOriginalNativeGestures(completion: @escaping @MainActor @Sendable (Bool) -> Void = { _ in }) {
        workQueue.async {
            guard let backup = loadBackup() else {
                Task { @MainActor in completion(true) }
                return
            }

            let ok = applyBackup(
                backup,
                write: { domain, key, value in writeExactUserDomainValue(domain: domain, key: key, value: value) },
                delete: { domain, key in writeExactUserDomainValue(domain: domain, key: key, value: nil) }
            )

            if ok {
                let activated = activateTrackpadSettings()
                restartDock()
                let cleared = activated ? clearBackup() : false
                Task { @MainActor in completion(activated && cleared) }
            } else {
                Task { @MainActor in completion(false) }
            }
        }
    }

    // MARK: - Backup storage

    private enum LegacyV2BackupEntry: Codable {
        case value(Int)
        case absent
    }

    private static var backupFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Grindow", isDirectory: true)
            .appendingPathComponent("native-gesture-backup.json")
    }

    static func saveBackup(_ backup: [String: BackupEntry], to url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(backup) else {
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func loadBackup(from url: URL) -> [String: BackupEntry]? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: BackupEntry].self, from: data) else {
            return nil
        }
        return decoded
    }

    private static func loadBackup() -> [String: BackupEntry]? {
        if let url = backupFileURL, let fileBackup = loadBackup(from: url) {
            return fileBackup
        }
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: backupKey),
           let decoded = try? JSONDecoder().decode([String: BackupEntry].self, from: data) {
            return decoded
        }
        if let data = defaults.data(forKey: legacyV2BackupKey),
           let v2 = try? JSONDecoder().decode([String: LegacyV2BackupEntry].self, from: data) {
            var migrated: [String: BackupEntry] = [:]
            for (k, entry) in v2 {
                switch entry {
                case .value(let n):
                    migrated[k] = BackupEntry.encode(NSNumber(value: n)) ?? .absent
                case .absent:
                    migrated[k] = .absent
                }
            }
            return migrated
        }
        if let legacy = defaults.dictionary(forKey: legacyBackupKey) as? [String: Int] {
            var migrated: [String: BackupEntry] = [:]
            for domain in trackpadDomains {
                for key in managedKeys {
                    let id = "\(domain)/\(key)"
                    if let n = legacy[id], let encoded = BackupEntry.encode(NSNumber(value: n)) {
                        migrated[id] = encoded
                    } else {
                        migrated[id] = .absent
                    }
                }
            }
            return migrated
        }
        return nil
    }

    private static func saveBackup(_ backup: [String: BackupEntry]) -> Bool {
        guard let url = backupFileURL, saveBackup(backup, to: url) else {
            return false
        }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: backupKey)
        defaults.removeObject(forKey: legacyV2BackupKey)
        defaults.removeObject(forKey: legacyBackupKey)
        return true
    }

    static func clearBackup(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    private static func clearBackup() -> Bool {
        var cleared = true
        if let url = backupFileURL {
            cleared = clearBackup(at: url)
        }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: backupKey)
        defaults.removeObject(forKey: legacyV2BackupKey)
        defaults.removeObject(forKey: legacyBackupKey)
        return cleared
    }

    // MARK: - Preference helpers

    /// Reads ONLY the exact `(currentUser, anyHost)` preference store for `domain`,
    /// preserving the exact property list type (Bool, Int, String, etc.).
    private static func readExactUserDomainValue(domain: String, key: String) -> Any? {
        CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(
            key as CFString,
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    /// Writes or deletes (`value == nil`) a key in the exact `(currentUser, anyHost)`
    /// domain store with its exact CoreFoundation property list type.
    private static func writeExactUserDomainValue(domain: String, key: String, value: Any?) -> Bool {
        let cfValue: CFPropertyList? = value.map { $0 as AnyObject }
        CFPreferencesSetValue(
            key as CFString,
            cfValue,
            domain as CFString,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private static func maxTrackpadValue(for key: String, defaultValue: Int) -> Int {
        var sawValue = false
        var best = 0
        for domain in trackpadDomains {
            // Pick up changes System Settings made after launch.
            CFPreferencesAppSynchronize(domain as CFString)
            if let number = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? NSNumber {
                sawValue = true
                best = max(best, number.intValue)
            }
        }
        return sawValue ? best : defaultValue
    }

    private static func dockBool(for key: String, defaultValue: Bool) -> Bool {
        CFPreferencesAppSynchronize(dockDomain as CFString)
        guard let value = CFPreferencesCopyAppValue(key as CFString, dockDomain as CFString) else {
            return defaultValue
        }
        if let boolVal = value as? Bool { return boolVal }
        if let numVal = value as? NSNumber { return numVal.boolValue }
        return defaultValue
    }

    /// Pushes updated trackpad gesture preferences into WindowServer/HID immediately
    /// (just writing the plist + restarting Dock leaves the live multitouch driver stale).
    private static func activateTrackpadSettings() -> Bool {
        let toolPath = "/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings"
        guard FileManager.default.isExecutableFile(atPath: toolPath) else { return true }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = ["-u"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func restartDock() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["Dock"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }
}
