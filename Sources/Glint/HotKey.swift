import Carbon.HIToolbox

/// System-wide hotkey via Carbon. Needs no Accessibility permission and costs nothing while idle.
final class HotKey {
    private var ref: EventHotKeyRef?
    private let id: UInt32
    /// False if macOS refused the combination.
    private(set) var isRegistered = false

    nonisolated(unsafe) private static var handlers: [UInt32: () -> Void] = [:]
    nonisolated(unsafe) private static var installed = false

    init(keyCode: Int, modifiers: Int, id: UInt32 = 1, handler: @escaping () -> Void) {
        self.id = id
        HotKey.handlers[id] = handler
        HotKey.installHandler()
        let hotKeyID = EventHotKeyID(signature: OSType(0x474C_4E54) /* 'GLNT' */, id: id)
        isRegistered = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), hotKeyID, GetApplicationEventTarget(), 0, &ref) == noErr
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.handlers[id] = nil
    }

    private static func installHandler() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            HotKey.handlers[hk.id]?()
            return noErr
        }, 1, &spec, nil, nil)
    }
}
