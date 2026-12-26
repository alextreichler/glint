import AppKit
import AVFoundation
import CoreAudio
import IOKit

enum RecordMode: Int { case area, window, screen }

/// What to record. Rects are in Cocoa global coordinates.
enum RecordTarget {
    case screen(NSScreen)
    case area(NSScreen, NSRect)
    case window(WindowInfo)
}

/// An on-screen window as the window server sees it.
struct WindowInfo: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let frame: NSRect
    /// False while minimised, hidden or on another Space.
    let isOnScreen: Bool

    private init?(_ d: [String: Any]) {
        guard let id = d[kCGWindowNumber as String] as? CGWindowID,
              let pid = d[kCGWindowOwnerPID as String] as? pid_t,
              let b = d[kCGWindowBounds as String] as? NSDictionary,
              let r = CGRect(dictionaryRepresentation: b) else { return nil }
        self.id = id
        self.pid = pid
        isOnScreen = d[kCGWindowIsOnscreen as String] as? Bool ?? false
        // Quartz counts down from the top of the primary display, Cocoa up from its bottom.
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        frame = NSRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height)
    }

    /// Ordinary windows of regular apps, front to back. Background apps are left out because tiling
    /// window managers and similar tools lay transparent border windows right on top of real ones.
    static func onScreen() -> [WindowInfo] {
        let apps = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { d in
            guard d[kCGWindowLayer as String] as? Int == 0, d[kCGWindowAlpha as String] as? Double ?? 1 > 0,
                  let w = WindowInfo(d), apps.contains(w.pid), w.pid != getpid(), w.frame.width >= 60, w.frame.height >= 60 else { return nil }
            return w
        }
    }

    /// Current state of a window; nil once it has been closed.
    static func find(_ id: CGWindowID) -> WindowInfo? {
        // Unlike CGWindowListCopyWindowInfo, this also finds minimised windows. It takes bare IDs, not CFNumbers.
        var ids: [UnsafeRawPointer?] = [UnsafeRawPointer(bitPattern: UInt(id))]
        guard let array = CFArrayCreate(nil, &ids, 1, nil) else { return nil }
        return (CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]])?.first.flatMap(WindowInfo.init)
    }
}

/// Remembered recording choices.
enum RecordSettings {
    private static let d = UserDefaults.standard
    private static let none = "none"

    static var mode: RecordMode {
        get { RecordMode(rawValue: d.integer(forKey: "record.mode")) ?? .area }
        set { d.set(newValue.rawValue, forKey: "record.mode") }
    }
    static var systemAudio: Bool {
        get { d.bool(forKey: "record.systemAudio") }
        set { d.set(newValue, forKey: "record.systemAudio") }
    }
    /// Also save a GIF of the video.
    static var gif: Bool {
        get { d.bool(forKey: "record.gif") }
        set { d.set(newValue, forKey: "record.gif") }
    }
    static var countdown: Bool {
        get { d.object(forKey: "record.countdown") as? Bool ?? true }
        set { d.set(newValue, forKey: "record.countdown") }
    }
    static var microphones: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    }
    static var cameras: [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                         mediaType: .video, position: .unspecified).devices
    }
    /// Macs disconnect their own microphone while the lid is closed; it then records pure silence.
    static func isShutOff(_ mic: AVCaptureDevice) -> Bool {
        guard mic.transportType == Int32(bitPattern: kAudioDeviceTransportTypeBuiltIn) else { return false }
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, nil, 0)?.takeRetainedValue() as? Bool ?? false
    }

    /// The default microphone unless another (or none) was chosen. If that one is shut off, one that works.
    static var microphone: AVCaptureDevice? {
        get {
            let id = d.string(forKey: "record.microphone")
            if id == none { return nil }
            let all = microphones
            let wanted = [all.first { $0.uniqueID == id }, AVCaptureDevice.default(for: .audio)].compactMap { $0 }
            if let mic = wanted.first(where: { !isShutOff($0) }) { return mic }
            // Real hardware before virtual devices, which are usually silent.
            let working = all.filter { !isShutOff($0) }
            return working.first { $0.transportType != Int32(bitPattern: kAudioDeviceTransportTypeVirtual) } ?? working.first
        }
        set { d.set(newValue?.uniqueID ?? none, forKey: "record.microphone") }
    }
    /// Off until chosen.
    static var camera: AVCaptureDevice? {
        get {
            guard let id = d.string(forKey: "record.camera") else { return nil }
            return cameras.first { $0.uniqueID == id }
        }
        set { d.set(newValue?.uniqueID ?? none, forKey: "record.camera") }
    }
}

/// Dimmed live overlay on every display for choosing what to record.
@MainActor
final class RecordPicker {
    private var windows: [OverlayWindow] = []
    private var views: [PickerView] = []
    private let onScreenWindows = WindowInfo.onScreen()
    private let finish: (RecordTarget?) -> Void
    private var bar: RecordBar!

    private(set) var mode = RecordSettings.mode
    private(set) var target: RecordTarget? { didSet { refresh() } }

    /// `finish` gets nil if cancelled.
    init(finish: @escaping (RecordTarget?) -> Void) { self.finish = finish }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let w = OverlayWindow(screen: screen)
            w.level = .statusBar                                        // below pop-up menus
            w.isOpaque = false
            w.backgroundColor = NSColor(white: 0, alpha: 0.01)          // fully clear pixels let clicks through
            w.ignoresMouseEvents = false
            let v = PickerView(screen: screen, picker: self)
            w.contentView = v
            windows.append(w)
            views.append(v)
        }
        let i = windows.firstIndex { $0.frame.contains(NSEvent.mouseLocation) } ?? 0
        bar = RecordBar(picker: self)
        let f = views[i].bounds
        bar.fit(width: f.width - 24)
        // Clear of the Dock, wherever it is.
        let free = NSScreen.screens[i].visibleFrame.offsetBy(dx: -NSScreen.screens[i].frame.minX, dy: -NSScreen.screens[i].frame.minY)
        bar.setFrameOrigin(NSPoint(x: max(12, min((free.midX - bar.frame.width / 2).rounded(), f.width - bar.frame.width - 12)), y: free.minY + 40))
        views[i].addSubview(bar)
        for w in windows { w.orderFrontRegardless() }
        windows[i].makeKeyAndOrderFront(nil)
        windows[i].makeFirstResponder(views[i])
        setMode(mode)
    }

    func setMode(_ m: RecordMode) {
        mode = m
        RecordSettings.mode = m
        if m == .screen, let screen = bar.window?.screen ?? NSScreen.main { target = .screen(screen) } else { target = nil }
    }

    func select(_ t: RecordTarget?) { target = t }

    func window(at p: NSPoint) -> WindowInfo? { onScreenWindows.first { $0.frame.contains(p) } }

    func record() {
        guard let target else { return }
        close()
        finish(target)
    }

    func cancel() {
        close()
        finish(nil)
    }

    private func close() {
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        views.removeAll()
    }

    private func refresh() {
        bar.refresh()
        views.forEach { $0.refresh() }
    }
}

private final class PickerView: NSView {
    private let screen: NSScreen
    private weak var picker: RecordPicker?      // AppKit can deliver tracking events after the picker is gone
    private let dim: DimView
    private var hovered: WindowInfo?
    private var isPointedAt = false

    private enum Drag { case none, creating(NSPoint), moving(NSRect, NSPoint), resizing(Handle, NSRect, NSPoint) }
    private var drag: Drag = .none

    init(screen: NSScreen, picker: RecordPicker) {
        self.screen = screen
        self.picker = picker
        dim = DimView(frame: NSRect(origin: .zero, size: screen.frame.size))
        super.init(frame: dim.frame)
        wantsLayer = true
        addSubview(dim)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func local(_ r: NSRect) -> NSRect { r.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY) }

    /// The selected area, if it's on this screen, in view coordinates.
    private var area: NSRect? {
        if case let .area(s, r)? = picker?.target, s == screen { return local(r) }
        return nil
    }

    private func setArea(_ r: NSRect) {
        let a = backingAlignedRect(r.standardized.intersection(bounds), options: .alignAllEdgesNearest)
        picker?.select(.area(screen, a.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY)))
    }

    func refresh() {
        guard let picker else { return }
        var shown: NSRect?
        dim.strength = 1
        switch picker.target {
        case let .screen(s)?:
            if s == screen { shown = bounds }
            // Half-lit while pointed at: a click will choose it.
            dim.strength = s != screen && isPointedAt ? 0.4 : 1
        case .area?: shown = area
        case let .window(w)?: shown = local(w.frame).intersection(bounds)
        case nil: if picker.mode == .window, let hovered { shown = local(hovered.frame).intersection(bounds) }
        }
        if let r = shown, r.isEmpty { shown = nil }
        let isArea = picker.mode == .area
        let k = screen.backingScaleFactor
        dim.update(selection: shown, pixelSize: isArea ? shown.map { CGSize(width: $0.width * k, height: $0.height * k) } : nil,
                   showHandles: isArea)
    }

    override func mouseMoved(with event: NSEvent) {
        guard let picker else { return }
        let p = convert(event.locationInWindow, from: nil)
        let overBar = hitTest(p).map { $0 !== self } ?? false
        (picker.mode == .area && !overBar ? NSCursor.crosshair : .arrow).set()
        hovered = overBar ? nil : picker.window(at: NSEvent.mouseLocation)
        isPointedAt = !overBar
        if picker.mode != .area { refresh() }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        isPointedAt = false
        refresh()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        guard let picker else { return }
        let p = convert(event.locationInWindow, from: nil)
        switch picker.mode {
        case .screen: picker.select(.screen(screen))
        case .window: picker.select(picker.window(at: NSEvent.mouseLocation).map { .window($0) })
        case .area:
            if let a = area {
                if let h = Handle.all.first(where: { hypot($0.point(in: a).x - p.x, $0.point(in: a).y - p.y) <= 10 }) {
                    drag = .resizing(h, a, p)
                    return
                }
                if a.contains(p) { drag = .moving(a, p); return }
            }
            drag = .creating(p)
            picker.select(nil)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .none: break
        case let .creating(s):
            setArea(NSRect(x: min(s.x, p.x), y: min(s.y, p.y), width: abs(p.x - s.x), height: abs(p.y - s.y)))
        case let .moving(o, s):
            setArea(NSRect(x: min(max(o.minX + p.x - s.x, 0), bounds.width - o.width),
                           y: min(max(o.minY + p.y - s.y, 0), bounds.height - o.height), width: o.width, height: o.height))
        case let .resizing(h, o, s):
            var x0 = o.minX, x1 = o.maxX, y0 = o.minY, y1 = o.maxY
            if h.dx < 0 { x0 += p.x - s.x } else if h.dx > 0 { x1 += p.x - s.x }
            if h.dy < 0 { y0 += p.y - s.y } else if h.dy > 0 { y1 += p.y - s.y }
            setArea(NSRect(x: min(x0, x1), y: min(y0, y1), width: abs(x1 - x0), height: abs(y1 - y0)))
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .none = drag { return }
        drag = .none
        // Too small to be deliberate, and too small to encode.
        if let a = area, a.width < 32 || a.height < 32 { picker?.select(nil) }
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 53: picker?.cancel()
        case 36, 76: picker?.record()
        default:
            switch event.charactersIgnoringModifiers {
            case "1": picker?.setMode(.area)
            case "2": picker?.setMode(.window)
            case "3": picker?.setMode(.screen)
            default: super.keyDown(with: event)
            }
        }
    }
}

/// Mode, microphone, camera and system audio choices, plus Record.
private final class RecordBar: NSVisualEffectView {
    private weak var picker: RecordPicker?      // AppKit can deliver tracking events after the picker is gone
    private let modes = NSSegmentedControl(labels: ["Area", "Window", "Screen"], trackingMode: .selectOne, target: nil, action: nil)
    private let mic = NSPopUpButton()
    private let cam = NSPopUpButton()
    private let look = NSPopUpButton(frame: .zero, pullsDown: true)
    private let options = NSPopUpButton(frame: .zero, pullsDown: true)
    private var deviceWidths: [NSLayoutConstraint] = []
    private let stack = NSStackView()
    private let record = NSButton(title: "Record", target: nil, action: nil)
    private let mics = RecordSettings.microphones
    private let cams = RecordSettings.cameras

    init(picker: RecordPicker) {
        self.picker = picker
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true

        fill(mic, "No microphone", mics, RecordSettings.microphone)
        mic.autoenablesItems = false
        for (i, m) in mics.enumerated() where RecordSettings.isShutOff(m) {
            mic.item(at: i + 1)?.title += " (off: lid closed)"
            mic.item(at: i + 1)?.isEnabled = false
        }
        fill(cam, "No camera", cams, RecordSettings.camera)
        look.addItem(withTitle: "Look")
        look.toolTip = "Camera shape, border and background"
        CameraStyleMenu.shared.add(to: look.menu!)
        look.isEnabled = cam.indexOfSelectedItem > 0
        options.addItem(withTitle: "Options")
        options.menu?.autoenablesItems = false
        for (title, tip, isOn, action) in [
            ("Record System Audio", "Sound from the apps being recorded", RecordSettings.systemAudio, #selector(systemChanged(_:))),
            ("Also Save GIF", "A silent GIF of the video. Best for short clips.", RecordSettings.gif, #selector(gifChanged(_:))),
            ("3-Second Countdown", "", RecordSettings.countdown, #selector(countdownChanged(_:))),
        ] as [(String, String, Bool, Selector)] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = isOn ? .on : .off
            item.toolTip = tip
            options.menu?.addItem(item)
        }
        modes.toolTip = "Area (1), Window (2), Screen (3)"
        record.bezelColor = .systemRed
        record.toolTip = "Start recording (Enter)"
        let cancel = NSButton(title: "Cancel", target: self, action: #selector(cancelTapped))
        for (c, a) in [(modes, #selector(modeChanged)), (mic, #selector(micChanged)), (cam, #selector(camChanged)),
                       (record, #selector(recordTapped))] as [(NSControl, Selector)] {
            c.target = self
            c.action = a
        }

        stack.setViews([modes, mic, cam, look, options, cancel, record], in: .leading)
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        for v in stack.views { (v as? NSControl)?.refusesFirstResponder = true }
        deviceWidths = [mic, cam].map { $0.widthAnchor.constraint(equalToConstant: 170) }
        NSLayoutConstraint.activate(deviceWidths)
        setFrameSize(stack.fittingSize)
        stack.frame = bounds
        stack.autoresizingMask = [.width, .height]
        addSubview(stack)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Narrows the device menus, and then the gaps, on small screens.
    func fit(width: CGFloat) {
        let extra = stack.fittingSize.width - width
        if extra > 0 {
            deviceWidths.forEach { $0.constant = max(90, 170 - extra / 2) }
            if stack.fittingSize.width > width { stack.spacing = 6 }
        }
        setFrameSize(stack.fittingSize)
    }

    private func fill(_ p: NSPopUpButton, _ none: String, _ devices: [AVCaptureDevice], _ selected: AVCaptureDevice?) {
        // Straight into the menu: addItem(withTitle:) on the button drops duplicate names.
        for title in [none] + devices.map(\.localizedName) {
            p.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        p.selectItem(at: devices.firstIndex { $0.uniqueID == selected?.uniqueID }.map { $0 + 1 } ?? 0)
        p.cell?.lineBreakMode = .byTruncatingTail
    }

    func refresh() {
        guard let picker else { return }
        modes.selectedSegment = picker.mode.rawValue
        record.isEnabled = picker.target != nil
    }

    @objc private func modeChanged() { if let m = RecordMode(rawValue: modes.selectedSegment) { picker?.setMode(m) } }
    @objc private func micChanged() { RecordSettings.microphone = mic.indexOfSelectedItem > 0 ? mics[mic.indexOfSelectedItem - 1] : nil }
    @objc private func camChanged() {
        RecordSettings.camera = cam.indexOfSelectedItem > 0 ? cams[cam.indexOfSelectedItem - 1] : nil
        look.isEnabled = cam.indexOfSelectedItem > 0
    }
    private func flip(_ item: NSMenuItem) -> Bool {
        item.state = item.state == .on ? .off : .on
        return item.state == .on
    }
    @objc private func systemChanged(_ item: NSMenuItem) { RecordSettings.systemAudio = flip(item) }
    @objc private func gifChanged(_ item: NSMenuItem) { RecordSettings.gif = flip(item) }
    @objc private func countdownChanged(_ item: NSMenuItem) { RecordSettings.countdown = flip(item) }
    @objc private func recordTapped() { picker?.record() }
    @objc private func cancelTapped() { picker?.cancel() }

    override func mouseDown(with event: NSEvent) {}     // clicks between controls don't select what's behind
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
