import AppKit
import Carbon.HIToolbox

/// A system-wide key combination. This uses the long-standing hot-key
/// service, which needs no Accessibility or Input Monitoring permission
/// because the app is told only about its own combination, not other keys.
final class HotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void
    private let number: UInt32
    private static var made: UInt32 = 0

    /// Returns nil if the combination could not be registered (usually
    /// because another app or the system already owns it).
    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.action = action
        Self.made += 1
        number = Self.made

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData else { return noErr }
                let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                // Every combination OMNIS owns is reported to every handler: each acts only on its own.
                var pressed = EventHotKeyID()
                let read = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                             MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                guard read == noErr, pressed.id == hotKey.number else { return OSStatus(eventNotHandledErr) }
                DispatchQueue.main.async { hotKey.action() }
                return noErr
            },
            1, &eventType, context, &handlerRef
        )
        guard installed == noErr else { return nil }

        let identifier = EventHotKeyID(signature: OSType(0x4F4D_4E53) /* "OMNS" */, id: number)
        let registered = RegisterEventHotKey(keyCode, modifiers, identifier, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard registered == noErr, hotKeyRef != nil else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            handlerRef = nil
            return nil
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }

    static func controlSpace(action: @escaping () -> Void) -> HotKey? {
        HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey), action: action)
    }

    /// Control-Command-U: start listening at once. Command-U alone is underline or "view source" in
    /// most apps, and a system-wide combination would take it away from all of them.
    static func listen(action: @escaping () -> Void) -> HotKey? {
        HotKey(keyCode: UInt32(kVK_ANSI_U), modifiers: UInt32(controlKey | cmdKey), action: action)
    }
    static let listenLabel = "\u{2303}\u{2318}U"
}
