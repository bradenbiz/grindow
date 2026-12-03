import Carbon.HIToolbox
import Foundation

/// Registers global 2D grid-navigation hotkeys via Carbon's `RegisterEventHotKey`.
/// Requires no additional TCC permissions and does not tap keyboard events globally.
@MainActor
final class HotkeyManager: ObservableObject {
    static let shared = HotkeyManager()

    @Published private(set) var isRegistered = false
    @Published private(set) var registrationError: String?

    var onDirection: ((SwipeDirection) -> Void)?

    private var eventHandler: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var activePreset: HotkeyModifierPreset?

    // 'GRND'
    private static let signature: OSType = 0x4752_4E44

    private static let keyBindings: [(id: UInt32, keyCode: UInt32, direction: SwipeDirection)] = [
        (1, UInt32(kVK_UpArrow), .up),
        (2, UInt32(kVK_DownArrow), .down),
        (3, UInt32(kVK_LeftArrow), .left),
        (4, UInt32(kVK_RightArrow), .right)
    ]

    private init() {}

    func apply(enabled: Bool, preset: HotkeyModifierPreset) {
        guard enabled else {
            unregister()
            return
        }
        if isRegistered, activePreset == preset, registrationError == nil {
            return
        }
        register(preset: preset)
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandler {
            RemoveEventHandler(handler)
            eventHandler = nil
        }
        activePreset = nil
        isRegistered = false
        registrationError = nil
    }

    private func register(preset: HotkeyModifierPreset) {
        unregister()
        guard installHandlerIfNeeded() else {
            registrationError = "Could not install global shortcut handler."
            return
        }

        let modifiers = carbonModifiers(for: preset)
        var refs: [EventHotKeyRef] = []
        for binding in Self.keyBindings {
            var ref: EventHotKeyRef?
            let hotKeyID = EventHotKeyID(signature: Self.signature, id: binding.id)
            let status = RegisterEventHotKey(
                binding.keyCode,
                modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                refs.append(ref)
            } else {
                for existing in refs { UnregisterEventHotKey(existing) }
                if let handler = eventHandler {
                    RemoveEventHandler(handler)
                    eventHandler = nil
                }
                registrationError = "Shortcut \(preset.shortLabel) is already in use by another app."
                isRegistered = false
                return
            }
        }

        hotKeyRefs = refs
        activePreset = preset
        isRegistered = true
        registrationError = nil
    }

    private func installHandlerIfNeeded() -> Bool {
        if eventHandler != nil { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ -> OSStatus in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let result = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard result == noErr, hotKeyID.signature == HotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = hotKeyID.id
                DispatchQueue.main.async {
                    HotkeyManager.shared.handleHotKey(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandler
        )
        return status == noErr
    }

    private func handleHotKey(id: UInt32) {
        guard let binding = Self.keyBindings.first(where: { $0.id == id }) else { return }
        onDirection?(binding.direction)
    }

    private func carbonModifiers(for preset: HotkeyModifierPreset) -> UInt32 {
        switch preset {
        case .controlOption:
            return UInt32(controlKey | optionKey)
        case .controlShift:
            return UInt32(controlKey | shiftKey)
        case .optionShift:
            return UInt32(optionKey | shiftKey)
        case .controlOptionShift:
            return UInt32(controlKey | optionKey | shiftKey)
        }
    }
}
