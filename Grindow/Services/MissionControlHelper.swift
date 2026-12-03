@preconcurrency import ApplicationServices
import AppKit

/// Creates new Desktop Spaces without disabling SIP by driving Mission Control's
/// language-independent `mc.spaces.add` Accessibility button (adapted from
/// Buecherfresser/floe).
///
/// Mission Control exposes:
///   macOS 26 (Dock):          AXGroup(mc) -> AXGroup(mc.display) -> AXGroup(mc.spaces) -> AXButton(mc.spaces.add)
///   macOS 27 (WindowManager): AXGroup(mc.display) -> AXGroup(mc.spaces) -> AXButton(mc.spaces.add)
enum MissionControlHelper {
    private static let missionControlURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
    private static let openTimeout: TimeInterval = 2.0
    private static let settleDelay: useconds_t = 320_000

    enum Result: Equatable {
        case created
        case missingAccessibility
        case missionControlFailed
        case addButtonNotFound
    }

    /// Adds a regular Desktop Space on the display containing `displayPoint`
    /// (in CG global coordinates). Runs Mission Control briefly and closes it.
    /// Set `allowSingleDisplayFallback` to `true` only when the live display
    /// topology confirms a single connected display. Must be called off the main thread.
    static func addDesktop(
        onDisplayContaining displayPoint: CGPoint,
        allowSingleDisplayFallback: Bool = false
    ) -> Result {
        guard AXIsProcessTrusted() else { return .missingAccessibility }
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return .missionControlFailed
        }
        let wm = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.WindowManager").first
        let session = Session(
            dock: AXUIElementCreateApplication(dock.processIdentifier),
            windowManager: wm.map { AXUIElementCreateApplication($0.processIdentifier) }
        )

        let wasOpen = session.root() != nil
        if !wasOpen {
            NSWorkspace.shared.open(missionControlURL)
            guard session.waitUntil({ $0.root() != nil }, timeout: openTimeout) else {
                return .missionControlFailed
            }
        }

        let pressed = session.pressAddDesktop(
            onDisplayContaining: displayPoint,
            allowSingleDisplayFallback: allowSingleDisplayFallback
        )

        if !wasOpen, session.root() != nil {
            NSWorkspace.shared.open(missionControlURL)
            _ = session.waitUntil({ $0.root() == nil }, timeout: openTimeout)
            usleep(settleDelay)
        }

        return pressed ? .created : .addButtonNotFound
    }

    private final class Session {
        private let dock: AXUIElement
        private let windowManager: AXUIElement?

        init(dock: AXUIElement, windowManager: AXUIElement?) {
            self.dock = dock
            self.windowManager = windowManager
        }

        func pressAddDesktop(
            onDisplayContaining point: CGPoint,
            allowSingleDisplayFallback: Bool
        ) -> Bool {
            let deadline = Date().addingTimeInterval(1.2)
            repeat {
                if let display = displayElement(
                    containing: point,
                    allowSingleDisplayFallback: allowSingleDisplayFallback
                ),
                   let addButton = descendant(of: display, identifier: "mc.spaces.add") {
                    let err = AXUIElementPerformAction(addButton, kAXPressAction as CFString)
                    usleep(MissionControlHelper.settleDelay)
                    return err == .success
                }
                usleep(50_000)
            } while Date() < deadline
            return false
        }

        func root() -> AXUIElement? {
            if let mc = children(of: dock).first(where: { identifier(of: $0) == "mc" }),
               !children(of: mc).isEmpty {
                return mc
            }
            if let windowManager,
               children(of: windowManager).contains(where: { identifier(of: $0) == "mc.display" }) {
                return windowManager
            }
            return nil
        }

        private func displayElement(
            containing point: CGPoint,
            allowSingleDisplayFallback: Bool
        ) -> AXUIElement? {
            guard let root = root() else { return nil }
            let displays = children(of: root).filter { identifier(of: $0) == "mc.display" }
            if let exact = displays.first(where: { frame(of: $0)?.contains(point) ?? false }) {
                return exact
            }
            // Only fall back when the display topology confirms a single connected display;
            // never risk adding a Desktop on the wrong monitor if AX temporarily exposes only one.
            return (allowSingleDisplayFallback && displays.count == 1) ? displays.first : nil
        }

        private func descendant(of element: AXUIElement, identifier target: String, depth: Int = 5) -> AXUIElement? {
            for child in children(of: element) {
                if identifier(of: child) == target { return child }
                if depth > 0, let found = descendant(of: child, identifier: target, depth: depth - 1) {
                    return found
                }
            }
            return nil
        }

        func waitUntil(_ condition: (Session) -> Bool, timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition(self) { return true }
                usleep(20_000)
            }
            return condition(self)
        }

        private func children(of element: AXUIElement) -> [AXUIElement] {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &ref) == .success else {
                return []
            }
            return ref as? [AXUIElement] ?? []
        }

        private func identifier(of element: AXUIElement) -> String? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXIdentifierAttribute as CFString, &ref) == .success else {
                return nil
            }
            return ref as? String
        }

        private func frame(of element: AXUIElement) -> CGRect? {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
                  AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
                  let posRef, let sizeRef,
                  CFGetTypeID(posRef) == AXValueGetTypeID(),
                  CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
                return nil
            }
            var origin = CGPoint.zero
            var size = CGSize.zero
            AXValueGetValue(posRef as! AXValue, .cgPoint, &origin)
            AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
            return CGRect(origin: origin, size: size)
        }
    }
}
