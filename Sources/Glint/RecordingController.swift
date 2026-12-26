import AppKit
import AVFoundation
import ScreenCaptureKit

/// Runs a recording from picking a target to the finished file.
@MainActor
final class RecordingController {
    private enum State { case idle, picking, preparing, recording, finishing }
    private var state = State.idle { didSet { onChange?() } }

    var onChange: (() -> Void)?
    var onCaptureError: ((Error) -> Void)?
    var isIdle: Bool { state == .idle }
    var isPicking: Bool { state == .picking }
    var isRecording: Bool { state == .recording }
    var isMakingGIF: Bool { gifTask != nil }

    private var picker: RecordPicker?
    private var previousApp: NSRunningApplication?
    private var hud: RecordingHUD?
    private var border: RecordingPanel?
    private var bubble: CameraBubble?
    private var drawing: Drawing?
    private var camera: Camera?
    private var recorder: Recorder?
    private var preparation: Task<Void, Never>?
    private var timer: Timer?
    private var levelTimer: Timer?
    private var tracker: DisplayLink?
    private var gifTask: Task<Void, Error>?
    private var startedAt = Date()
    private var startNow = false
    private var trackedWindow: WindowInfo?
    private var mapped: (window: NSRect, bubble: NSRect)?
    private var finishWaiters: [() -> Void] = []

    /// Hotkey: open the picker, or cancel / stop whatever is under way.
    func toggle() {
        switch state {
        case .idle: pick()
        case .picking: picker?.cancel()
        case .preparing: preparation?.cancel()
        case .recording: stop()
        case .finishing: gifTask?.cancel()      // the video is already saved
        }
    }

    /// Calls `then` once no recording is in progress, saving one that is.
    func finish(then: @escaping () -> Void) {
        guard state != .idle else { return then() }
        finishWaiters.append(then)
        if state != .finishing { toggle() }
    }

    // MARK: - Start

    private func pick() {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front?.processIdentifier == getpid() ? nil : front
        state = .picking
        let p = RecordPicker { [weak self] target in
            guard let self else { return }
            self.picker = nil
            if let target {
                self.prepare(target)
            } else {
                self.reactivatePreviousApp()
                self.becomeIdle()
            }
        }
        picker = p
        p.show()
    }

    private func reactivatePreviousApp() {
        guard let app = previousApp else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    private func prepare(_ target: RecordTarget) {
        state = .preparing
        preparation = Task {
            do {
                try await start(target)
            } catch {
                tearDown()
                becomeIdle()
                if error is CancellationError { return }
                if (error as NSError).domain == SCStreamErrorDomain { onCaptureError?(error) } else { show(error) }
            }
        }
    }

    private func start(_ target: RecordTarget) async throws {
        let microphone = RecordSettings.microphone, cameraDevice = RecordSettings.camera
        if microphone != nil { try await requestAccess(.audio) }
        if cameraDevice != nil { try await requestAccess(.video) }
        try Task.checkCancellation()

        let screen: NSScreen, region: NSRect
        switch target {
        case let .screen(s): (screen, region) = (s, s.visibleFrame)
        case let .area(s, r): (screen, region) = (s, r)
        case let .window(w):
            region = w.frame
            screen = NSScreen.screens.max { a, b in
                let x = a.frame.intersection(region), y = b.frame.intersection(region)
                return x.width * x.height < y.width * y.height
            } ?? NSScreen.screens[0]
            trackedWindow = w
            previousApp = NSRunningApplication(processIdentifier: w.pid) ?? previousApp
        }
        reactivatePreviousApp()

        // The HUD must be on screen before the filter is made, or Glint isn't listed as an app to exclude.
        let hud = RecordingHUD(screen: screen, onPrimary: { [weak self] in self?.hudPrimary() },
                               onDiscard: { [weak self] in self?.discard() },
                               onDraw: { [weak self] in self?.toggleDrawing() })
        self.hud = hud
        hud.show(.gettingReady)
        hud.orderFrontRegardless()
        switch target {
        case .screen: break
        case .area: border = Self.makeBorder(around: region, cornerRadius: 0)
        case .window:
            border = Self.makeBorder(around: region, cornerRadius: 14)
            // From the countdown on, so the border is right even if focusing the window moves it.
            tracker = DisplayLink(screen: screen) { [weak self] in self?.trackWindow() }
        }
        if let cameraDevice {
            let c = try Camera(device: cameraDevice)
            camera = c
            let side = min(CameraStyle.size, max(64, min(region.width, region.height) * 0.5)).rounded()
            let margin = min(24, side * 0.15)
            let b = CameraBubble(cameraFrame: NSRect(x: region.minX + margin, y: region.minY + margin, width: side, height: side))
            bubble = b
            b.container = { [weak self] in self?.trackedWindow?.frame ?? region }
            c.onFrame = { [weak b] picture in MainActor.assumeIsolated { b?.show(picture) } }
            b.onResize = { [weak c] in c?.fit(pixels: $0) }
            c.start()
            b.orderFrontRegardless()
        }

        let recorded = if case let .screen(s) = target { s.frame } else { region }
        let drawing = Drawing(region: recorded, hud: hud,
                              output: Recorder.outputSize(points: recorded.size, scale: screen.backingScaleFactor).width / recorded.width)
        self.drawing = drawing
        drawing.onToggle = { [weak hud] in hud?.isDrawing = $0 }
        if let trackedWindow { drawing.follow(trackedWindow.frame) }     // it may have moved since
        let recorder = try await makeRecorder(target, microphone: microphone)
        self.recorder = recorder
        recorder.onInterrupted = { [weak self] error in
            MainActor.assumeIsolated { self?.stop(because: error) }
        }
        recorder.warmUp()
        if microphone != nil {
            // From the countdown on, so a dead microphone shows before anything is said.
            levelTimer = Self.repeating(0.1) { [weak self] in
                if let peak = self?.recorder?.takeMicPeak() { self?.hud?.showMic(peak: peak) }
            }
        }
        updateCameraRect()

        startNow = !RecordSettings.countdown
        let start = ContinuousClock.now
        while !startNow, case let left = 3 - (ContinuousClock.now - start) / .seconds(1), left > 0 {
            hud.show(.countdown(Int(left.rounded(.up))))
            try await Task.sleep(for: .milliseconds(50))
        }
        // Without the full countdown, the camera and microphone may still be waking up.
        let ready = ContinuousClock.now
        while !recorder.isMicReady || camera.map({ $0.latestFrame == nil }) ?? false, ContinuousClock.now - ready < .seconds(2) {
            hud.show(.gettingReady)
            try await Task.sleep(for: .milliseconds(50))
        }
        try await recorder.start()
        startedAt = Date()
        state = .recording
        timer = Self.repeating(0.25) { [weak self] in self?.tick() }
        tick()
        if Task.isCancelled { stop() }
    }

    private func makeRecorder(_ target: RecordTarget, microphone: AVCaptureDevice?) async throws -> Recorder {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Glint-\(UUID().uuidString).mp4")
        var sourceRect: CGRect?
        let filter: SCContentFilter
        switch target {
        case let .window(w):
            guard let window = content.windows.first(where: { $0.windowID == w.id }) else { throw RecordingError.targetGone }
            filter = SCContentFilter(desktopIndependentWindow: window)
        case let .screen(screen), let .area(screen, _):
            guard let display = content.displays.first(where: { $0.displayID == screen.displayID }) else { throw RecordingError.targetGone }
            // Leave out Glint's own controls, but keep the camera bubble.
            filter = SCContentFilter(display: display,
                                     excludingApplications: content.applications.filter { $0.processID == getpid() },
                                     exceptingWindows: content.windows.filter { Int($0.windowID) == bubble?.windowNumber })
            if case let .area(_, r) = target {
                sourceRect = CGRect(x: r.minX - screen.frame.minX, y: screen.frame.maxY - r.maxY, width: r.width, height: r.height)
            }
        }
        return try Recorder(filter: filter, sourceRect: sourceRect, systemAudio: RecordSettings.systemAudio,
                            microphone: microphone, camera: trackedWindow == nil ? nil : camera,
                            drawing: drawing?.burnIn, url: url)
    }

    private func requestAccess(_ type: AVMediaType) async throws {
        if await !AVCaptureDevice.requestAccess(for: type) { throw AccessDenied(type: type) }
    }

    private static func repeating(_ interval: TimeInterval, _ action: @escaping @MainActor () -> Void) -> Timer {
        let t = Timer(timeInterval: interval, repeats: true) { _ in MainActor.assumeIsolated { action() } }
        RunLoop.main.add(t, forMode: .common)
        return t
    }

    private static func borderFrame(around r: NSRect) -> NSRect { r.insetBy(dx: -4, dy: -4) }

    /// Sits just outside `r`, above every window, and never appears in the recording.
    private static func makeBorder(around r: NSRect, cornerRadius: CGFloat) -> RecordingPanel {
        let p = RecordingPanel(frame: borderFrame(around: r))
        p.ignoresMouseEvents = true
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderColor = NSColor.systemRed.cgColor
        v.layer?.borderWidth = 3
        v.layer?.cornerRadius = cornerRadius
        p.contentView = v
        p.orderFrontRegardless()
        return p
    }

    /// The HUD's main button: skip the countdown, or stop.
    private func hudPrimary() {
        if state == .preparing { startNow = true } else { toggle() }
    }

    // MARK: - While recording

    /// Starts or ends drawing on what's being recorded.
    func toggleDrawing() {
        if state == .recording { drawing?.toggle() }
    }

    private func tick() {
        let s = Int(Date().timeIntervalSince(startedAt))
        hud?.show(.recording(String(format: "%d:%02d", s / 60, s % 60)))
    }

    /// Keeps the border and camera bubble with the recorded window.
    private func trackWindow() {
        guard let old = trackedWindow else { return }
        guard let now = WindowInfo.find(old.id) else { return stop() }      // window closed: keep what we have
        if now != old {
            // Carry the bubble along when the window moves.
            if let bubble {
                bubble.setFrameOrigin(NSPoint(x: bubble.frame.minX + now.frame.minX - old.frame.minX,
                                              y: bubble.frame.minY + now.frame.maxY - old.frame.maxY))
            }
            trackedWindow = now
            if now.frame.size != old.frame.size {
                border?.setFrame(Self.borderFrame(around: now.frame), display: true)
            } else {
                border?.setFrameOrigin(Self.borderFrame(around: now.frame).origin)
            }
            if now.isOnScreen != old.isOnScreen {
                if now.isOnScreen { border?.orderFrontRegardless() } else { border?.orderOut(nil) }
                drawing?.isShown = now.isOnScreen
            }
            drawing?.follow(now.frame)
        }
        updateCameraRect()
    }

    /// Maps the bubble's place over the window to output pixels, kept fully inside the frame.
    private func updateCameraRect() {
        guard let bubble, let recorder, let w = trackedWindow?.frame, w.width > 0 else { return }
        guard mapped == nil || mapped! != (w, bubble.frame) else { return }
        mapped = (w, bubble.frame)
        let k = recorder.size.width / recorder.pointWidth
        let side = bubble.frame.width * k
        // Measured from the top-left, where content stays put if the window is resized.
        let x = (bubble.frame.minX - w.minX) * k
        let y = recorder.size.height - (w.maxY - bubble.frame.minY) * k
        recorder.cameraRect = CGRect(x: min(max(x, 0), max(0, recorder.size.width - side)),
                                     y: min(max(y, 0), max(0, recorder.size.height - side)), width: side, height: side)
    }

    // MARK: - End

    private func stop(because error: Error? = nil) {
        guard state == .recording, let recorder else { return }
        state = .finishing
        let screen = hud?.screen ?? NSScreen.main ?? NSScreen.screens[0], wantsGIF = RecordSettings.gif
        tearDown()
        Task {
            do {
                try await recorder.stop()
                let url = try Exporter.saveRecording(recorder.url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                if let error { show(error) }
                if wantsGIF { try await makeGIF(from: url, on: screen) }
            } catch let failure {
                show(failure)
            }
            becomeIdle()
        }
    }

    private func makeGIF(from video: URL, on screen: NSScreen) async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("Glint-\(UUID().uuidString).gif")
        let hud = RecordingHUD(screen: screen, onPrimary: {}, onDiscard: { [weak self] in self?.gifTask?.cancel() }, onDraw: {})
        let task = Task.detached(priority: .userInitiated) {
            var shown = -1
            try await GIFExporter.export(video, to: temp) { done in
                let percent = Int(done * 100)
                guard percent != shown else { return }
                shown = percent
                DispatchQueue.main.async { hud.show(.makingGIF(done)) }
            }
        }
        gifTask = task
        onChange?()
        hud.show(.makingGIF(0))
        hud.orderFrontRegardless()
        defer {
            hud.orderOut(nil)
            gifTask = nil
        }
        do {
            try await task.value
        } catch is CancellationError {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([video, try Exporter.saveGIF(temp, of: video)])
    }

    private func discard() {
        if state == .preparing { preparation?.cancel(); return }
        guard state == .recording, let recorder else { return }
        state = .finishing
        tearDown()
        Task {
            try? await recorder.stop()
            try? FileManager.default.removeItem(at: recorder.url)
            becomeIdle()
        }
    }

    private func tearDown() {
        timer?.invalidate()
        timer = nil
        levelTimer?.invalidate()
        levelTimer = nil
        tracker?.stop()
        tracker = nil
        camera?.stop()
        drawing?.close()
        drawing = nil
        for p in [hud, border, bubble] as [NSPanel?] { p?.orderOut(nil) }
        hud = nil
        border = nil
        bubble = nil
        camera = nil
        if state == .preparing, let recorder { Task { try? await recorder.stop() } }   // releases the microphone
        recorder = nil
        trackedWindow = nil
        mapped = nil
    }

    private func becomeIdle() {
        preparation = nil
        state = .idle
        let waiters = finishWaiters
        finishWaiters = []
        waiters.forEach { $0() }
    }

    private struct AccessDenied: LocalizedError {
        let type: AVMediaType
        var name: String { type == .audio ? "Microphone" : "Camera" }
        var errorDescription: String? {
            "Glint doesn't have \(name.lowercased()) access. Allow it in System Settings → Privacy & Security → \(name), or choose “No \(name.lowercased())” when recording."
        }
    }

    private func show(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Recording problem"
        alert.informativeText = error.localizedDescription
        guard let denied = error as? AccessDenied else { alert.runModal(); return }
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(denied.name)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Calls `action` on every display refresh, up to 60 times a second: as often as frames are recorded.
@MainActor
private final class DisplayLink: NSObject {
    private var link: CADisplayLink?
    private let action: () -> Void

    init(screen: NSScreen, action: @escaping () -> Void) {
        self.action = action
        super.init()
        let l = screen.displayLink(target: self, selector: #selector(fire))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }
    func stop() { link?.invalidate() }
    @objc private func fire() { action() }
}

/// Small pill with elapsed time, microphone level, stop and discard. Never appears in the recording.
private final class RecordingHUD: RecordingPanel {
    enum Status: Equatable { case gettingReady, countdown(Int), recording(String), makingGIF(Double) }

    private let label = NSTextField(labelWithString: "")
    private let dot = NSView(frame: NSRect(x: 14, y: 13, width: 10, height: 10))
    private var primary: NSButton!
    private var secondary: NSButton!
    private var draw: NSButton!
    var isDrawing = false {
        didSet {
            draw.layer?.backgroundColor = isDrawing ? NSColor.controlAccentColor.cgColor : nil
            draw.setAccessibilitySelected(isDrawing)
        }
    }
    private let meter = NSView(), meterFill = NSView()
    private let micWarning = NSTextField(labelWithString: "Mic is silent")
    private var lastSound = Date()
    private var status: Status?
    private let onPrimary: () -> Void
    private let onDiscard: () -> Void
    private let onDraw: () -> Void

    init(screen: NSScreen, onPrimary: @escaping () -> Void, onDiscard: @escaping () -> Void, onDraw: @escaping () -> Void) {
        self.onPrimary = onPrimary
        self.onDiscard = onDiscard
        self.onDraw = onDraw
        let size = NSSize(width: 320, height: 36)
        super.init(frame: NSRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.minY + 16,
                                 width: size.width, height: size.height))
        isMovableByWindowBackground = true
        hasShadow = true
        let back = NSVisualEffectView()
        back.material = .hudWindow
        back.state = .active
        back.appearance = NSAppearance(named: .vibrantDark)
        back.wantsLayer = true
        back.layer?.cornerRadius = 18
        back.layer?.masksToBounds = true
        contentView = back
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.frame = NSRect(x: 32, y: 9, width: 124, height: 18)
        meter.frame = NSRect(x: 156, y: 15, width: 60, height: 6)
        meterFill.frame = NSRect(x: 0, y: 0, width: 0, height: 6)
        for (v, c) in [(meter, NSColor(white: 1, alpha: 0.2)), (meterFill, .systemGreen)] {
            v.wantsLayer = true
            v.layer?.backgroundColor = c.cgColor
            v.layer?.cornerRadius = 3
        }
        meter.addSubview(meterFill)
        meter.isHidden = true
        micWarning.font = .systemFont(ofSize: 11, weight: .semibold)
        micWarning.textColor = .systemOrange
        micWarning.alignment = .right
        micWarning.frame = NSRect(x: 146, y: 10, width: 76, height: 16)
        micWarning.toolTip = "The microphone is sending no sound at all. Check that it isn't muted, or stop and choose another."
        micWarning.isHidden = true
        draw = button(#selector(drawTapped), x: 226)
        draw.wantsLayer = true
        draw.layer?.cornerRadius = 6
        primary = button(#selector(primaryTapped), x: 256)
        secondary = button(#selector(discardTapped), x: 286)
        for v in [dot, label, meter, micWarning, draw, primary, secondary] as [NSView] { back.addSubview(v) }
    }

    private func button(_ action: Selector, x: CGFloat) -> NSButton {
        let b = NSButton(image: NSImage(), target: self, action: action)
        b.isBordered = false
        b.contentTintColor = .white
        b.frame = NSRect(x: x, y: 5, width: 26, height: 26)
        return b
    }

    private func set(_ b: NSButton, _ symbol: String?, _ tip: String = "") {
        b.isHidden = symbol == nil
        guard let symbol else { return }
        b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        b.toolTip = tip
    }

    func show(_ new: Status) {
        guard new != status else { return }
        status = new
        var red = false
        set(draw, nil)
        switch new {
        case .gettingReady:
            label.stringValue = "Getting ready…"
            set(primary, nil)
            set(secondary, "xmark", "Cancel")
        case let .countdown(n):
            label.stringValue = "Recording in \(n)…"
            set(primary, "play.fill", "Start now")
            set(secondary, "xmark", "Cancel")
        case let .recording(time):
            label.stringValue = time
            red = true
            set(draw, "pencil", "Draw on screen (\(Shortcut.Action.draw.shortcut.description))")
            set(primary, "stop.fill", "Stop and save")
            set(secondary, "trash", "Discard")
        case let .makingGIF(done):
            label.stringValue = "Making GIF… \(Int(done * 100))%"
            set(primary, nil)
            set(secondary, "xmark", "Cancel GIF (the video is already saved)")
            meter.isHidden = false
            meter.toolTip = nil
            meterFill.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
            meterFill.frame.size.width = CGFloat(done) * meter.bounds.width
        }
        dot.layer?.backgroundColor = (red ? NSColor.systemRed : .systemGray).cgColor
    }

    /// Even a quiet room isn't exactly zero, so a steady zero means the microphone is off or muted.
    func showMic(peak: Float) {
        if peak > 0 { lastSound = Date() }
        let silent = Date().timeIntervalSince(lastSound) > 1.5
        micWarning.isHidden = !silent
        meter.isHidden = silent
        meter.toolTip = "Microphone level"
        let db = 20 * log10(max(peak, 0.0001))              // -60...0 dB across the bar
        meterFill.frame.size.width = CGFloat(min(max((db + 60) / 60, 0), 1)) * meter.bounds.width
    }

    @objc private func primaryTapped() { onPrimary() }
    @objc private func discardTapped() { onDiscard() }
    @objc private func drawTapped() { onDraw() }
}
