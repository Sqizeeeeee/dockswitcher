import Carbon.HIToolbox

enum Shortcut: String, CaseIterable {
    case standard = "⌘ ;"
    case optionD = "⌃ ⌥ D"
    case shiftD = "⌃ ⇧ D"
    case off = "Выключено"

    var key: (Int, Int) {
        switch self {
        case .standard: (kVK_ANSI_Semicolon, cmdKey)
        case .optionD: (kVK_ANSI_D, controlKey | optionKey)
        case .shiftD: (kVK_ANSI_D, controlKey | shiftKey)
        case .off: (0, 0)
        }
    }
}

@MainActor
final class HotKey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var generation: UInt32 = 0
    private var held = false
    var action: (() -> Void)?

    func register(_ shortcut: Shortcut) -> Bool {
        if shortcut == .off {
            unregister()
            return true
        }
        if handler == nil {
            var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var key = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                        EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &key) == noErr,
                      key.signature == 0x44535754 else { return OSStatus(eventNotHandledErr) }
                let object = Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue()
                let id = key.id
                let pressed = GetEventKind(event) == kEventHotKeyPressed
                MainActor.assumeIsolated { object.receive(id: id, pressed: pressed) }
                return noErr
            }, 2, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return false }
        }
        let (code, modifiers) = shortcut.key
        let next = EventHotKeyID(signature: 0x44535754, id: generation &+ 1)
        var newRegistration: EventHotKeyRef?
        guard RegisterEventHotKey(UInt32(code), UInt32(modifiers), next, GetApplicationEventTarget(),
                                  0, &newRegistration) == noErr else { return false }
        unregister()
        generation = next.id
        registration = newRegistration
        return true
    }

    private func receive(id: UInt32, pressed: Bool) {
        guard registration != nil, id == generation else { return }
        let fire = pressed && !held
        held = pressed
        if fire { action?() }
    }

    private func unregister() {
        if let registration { UnregisterEventHotKey(registration) }
        registration = nil
        held = false
    }

    func stop() {
        unregister()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
