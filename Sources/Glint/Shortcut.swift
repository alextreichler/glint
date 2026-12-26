import AppKit
import Carbon.HIToolbox

/// A global shortcut, and the things that have one.
struct Shortcut: Equatable {
    enum Action: String, CaseIterable {
        case screenshot, record, draw
        var title: String {
            switch self {
            case .screenshot: "Screenshot"
            case .record: "Record / Stop"
            case .draw: "Draw"
            }
        }
        var fallback: Shortcut {
            // ⌘⇧2 is free by default on macOS (3/4/5/6 are taken by the system).
            Shortcut(keyCode: kVK_ANSI_2, modifiers: self == .screenshot ? [.command, .shift] : self == .record ? [.command, .shift, .option] : [.command, .shift, .control])
        }
        var shortcut: Shortcut {
            get {
                guard let v = UserDefaults.standard.array(forKey: "shortcut.\(rawValue)") as? [Int], v.count == 2 else { return fallback }
                return Shortcut(keyCode: v[0], modifiers: NSEvent.ModifierFlags(rawValue: UInt(v[1])))
            }
            nonmutating set {
                UserDefaults.standard.set(newValue == fallback ? nil : [newValue.keyCode, Int(newValue.modifiers.rawValue)], forKey: "shortcut.\(rawValue)")
                NotificationCenter.default.post(name: Shortcut.changed, object: nil)
            }
        }
    }

    static let changed = Notification.Name("GlintShortcutChanged")
    static let used: NSEvent.ModifierFlags = [.command, .shift, .option, .control]
    /// Actions whose shortcut macOS refused, because something else has it.
    @MainActor static var refused: Set<Action> = []
    /// While a new shortcut is being typed, so pressing the current one doesn't trigger it.
    @MainActor static var isPaused = false { didSet { NotificationCenter.default.post(name: changed, object: nil) } }

    let keyCode: Int
    let modifiers: NSEvent.ModifierFlags

    init(keyCode: Int, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(Self.used)
    }

    private static let functionKeys: [Int: Int] = [kVK_F1: 1, kVK_F2: 2, kVK_F3: 3, kVK_F4: 4, kVK_F5: 5, kVK_F6: 6, kVK_F7: 7, kVK_F8: 8, kVK_F9: 9, kVK_F10: 10,
                                                   kVK_F11: 11, kVK_F12: 12, kVK_F13: 13, kVK_F14: 14, kVK_F15: 15, kVK_F16: 16, kVK_F17: 17, kVK_F18: 18, kVK_F19: 19]
    private static let named: [Int: (String, String)] = [       // shown as, menu key equivalent
        kVK_Space: ("Space", " "), kVK_Return: ("↩", "\r"), kVK_Tab: ("⇥", "\t"), kVK_LeftArrow: ("←", "\u{F702}"),
        kVK_RightArrow: ("→", "\u{F703}"), kVK_UpArrow: ("↑", "\u{F700}"), kVK_DownArrow: ("↓", "\u{F701}"),
    ]

    /// Plain typing keys need a modifier, or they'd stop working everywhere else.
    var isUsable: Bool { !modifiers.intersection([.command, .option, .control]).isEmpty || Self.functionKeys[keyCode] != nil }

    var carbonModifiers: Int {
        [(NSEvent.ModifierFlags.command, cmdKey), (.shift, shiftKey), (.option, optionKey), (.control, controlKey)]
            .reduce(0) { modifiers.contains($1.0) ? $0 | $1.1 : $0 }
    }

    /// For `NSMenuItem.keyEquivalent`.
    var menuKey: String {
        if let n = Self.functionKeys[keyCode] { return String(UnicodeScalar(UInt16(NSF1FunctionKey + n - 1))!) }
        return Self.named[keyCode]?.1 ?? Self.character(keyCode)
    }

    var description: String {
        let m = [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter { modifiers.contains($0.0) }.map(\.1).joined()
        return m + (Self.functionKeys[keyCode].map { "F\($0)" } ?? Self.named[keyCode]?.0 ?? Self.character(keyCode).uppercased())
    }

    /// What a key types without modifiers in the current keyboard layout.
    private static func character(_ keyCode: Int) -> String {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "?" }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0, length = 0, chars = [UniChar](repeating: 0, count: 4)
        data.withUnsafeBytes { p in
            _ = UCKeyTranslate(p.bindMemory(to: UCKeyboardLayout.self).baseAddress!, UInt16(keyCode), UInt16(kUCKeyActionDown), 0,
                               UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &length, &chars)
        }
        return length > 0 ? String(utf16CodeUnits: chars, count: length) : "?"
    }
}

/// Click, then type a new shortcut. Esc cancels, Delete restores the default.
@MainActor
final class ShortcutButton: NSButton {
    private let shortcutAction: Shortcut.Action
    private var monitor: Any?
    var onChange: (() -> Void)?

    init(_ action: Shortcut.Action) {
        shortcutAction = action
        super.init(frame: .zero)
        bezelStyle = .rounded
        target = self
        self.action = #selector(clicked)
        toolTip = "Click, then type a shortcut. Esc cancels, Delete restores the default."
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        title = monitor == nil ? shortcutAction.shortcut.description : "Type shortcut…"
        setAccessibilityLabel("\(shortcutAction.title) shortcut, \(title)")
    }

    @objc private func clicked() {
        guard monitor == nil else { return stop() }
        Shortcut.isPaused = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) ?? true } ? event : nil
        }
        refresh()
    }

    /// Whether the event should carry on to the app.
    private func handle(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            if event.window !== window || !bounds.contains(convert(event.locationInWindow, from: nil)) { stop() }
            return true
        }
        let new = Shortcut(keyCode: Int(event.keyCode), modifiers: event.modifierFlags)
        if new.modifiers.isEmpty, new.keyCode == kVK_Escape {
            stop()
        } else if new.modifiers.isEmpty, new.keyCode == kVK_Delete {
            save(shortcutAction.fallback)
        } else if new.isUsable {
            save(new)
        } else {
            NSSound.beep()
        }
        return false
    }

    private func save(_ new: Shortcut) {
        if Shortcut.Action.allCases.contains(where: { $0 != shortcutAction && $0.shortcut == new }) { NSSound.beep(); return }
        stop()
        shortcutAction.shortcut = new
        refresh()
        onChange?()
    }

    func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        Shortcut.isPaused = false
        refresh()
    }
}
