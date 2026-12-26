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
    private var camera: Camera?
    private var recorder: Recorder?
    private var preparation: Task<Void, Never>?
    private var timer: Timer?
    private var levelTimer: Timer?
    private var tracker: DisplayLink?
    private var gifTask: Task<Void, Error>?
    private var startedAt = Date()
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
        let hud = RecordingHUD(screen: screen, onStop: { [weak self] in self?.toggle() },
                               onDiscard: { [weak self] in self?.discard() })
        self.hud = hud
        hud.show("Getting ready…", recording: false)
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

        for n in [3, 2, 1] {
            hud.show("Recording in \(n)…", recording: false)
            try await Task.sleep(for: .seconds(1))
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
                            microphone: microphone, camera: trackedWindow == nil ? nil : camera, url: url)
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

    // MARK: - While recording

    private func tick() {
        let s = Int(Date().timeIntervalSince(startedAt))
        hud?.show(String(format: "%d:%02d", s / 60, s % 60), recording: true)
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
            }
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
        let task = Task.detached(priority: .userInitiated) { try await GIFExporter.export(video, to: temp) }
        gifTask = task
        onChange?()
        let hud = RecordingHUD(screen: screen, onStop: {}, onDiscard: { task.cancel() })
        hud.show("Making GIF…", recording: false)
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
    private let label = NSTextField(labelWithString: "")
    private let dot = NSView(frame: NSRect(x: 14, y: 13, width: 10, height: 10))
    private var stopButton: NSButton!
    private let meter = NSView(), meterFill = NSView()
    private let micWarning = NSTextField(labelWithString: "Mic is silent")
    private var lastSound = Date()
    private let onStop: () -> Void
    private let onDiscard: () -> Void

    init(screen: NSScreen, onStop: @escaping () -> Void, onDiscard: @escaping () -> Void) {
        self.onStop = onStop
        self.onDiscard = onDiscard
        let size = NSSize(width: 290, height: 36)
        super.init(frame: NSRect(x: screen.frame.midX - size.width / 2, y: screen.visibleFrame.minY + 16,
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
        label.frame = NSRect(x: 32, y: 9, width: 122, height: 18)
        stopButton = button("stop.fill", "Stop and save", #selector(stopTapped), x: 226)
        meter.frame = NSRect(x: 156, y: 15, width: 60, height: 6)
        meterFill.frame = NSRect(x: 0, y: 0, width: 0, height: 6)
        for (v, c) in [(meter, NSColor(white: 1, alpha: 0.2)), (meterFill, .systemGreen)] {
            v.wantsLayer = true
            v.layer?.backgroundColor = c.cgColor
            v.layer?.cornerRadius = 3
        }
        meter.addSubview(meterFill)
        meter.toolTip = "Microphone level"
        meter.isHidden = true
        micWarning.font = .systemFont(ofSize: 11, weight: .semibold)
        micWarning.textColor = .systemOrange
        micWarning.alignment = .right
        micWarning.frame = NSRect(x: 136, y: 10, width: 86, height: 16)
        micWarning.toolTip = "The microphone is sending no sound at all. Check that it isn't muted, or stop and choose another."
        micWarning.isHidden = true
        for v in [dot, label, meter, micWarning, stopButton, button("trash", "Discard", #selector(discardTapped), x: 256)] as [NSView] {
            back.addSubview(v)
        }
    }

    private func button(_ symbol: String, _ tip: String, _ action: Selector, x: CGFloat) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage(),
                         target: self, action: action)
        b.isBordered = false
        b.contentTintColor = .white
        b.toolTip = tip
        b.frame = NSRect(x: x, y: 5, width: 26, height: 26)
        return b
    }

    func show(_ text: String, recording: Bool) {
        if label.stringValue != text { label.stringValue = text }
        dot.layer?.backgroundColor = (recording ? NSColor.systemRed : .systemGray).cgColor
        stopButton.isHidden = !recording
    }

    /// Even a quiet room isn't exactly zero, so a steady zero means the microphone is off or muted.
    func showMic(peak: Float) {
        if peak > 0 { lastSound = Date() }
        let silent = Date().timeIntervalSince(lastSound) > 1.5
        micWarning.isHidden = !silent
        meter.isHidden = silent
        let db = 20 * log10(max(peak, 0.0001))              // -60...0 dB across the bar
        meterFill.frame.size.width = CGFloat(min(max((db + 60) / 60, 0), 1)) * meter.bounds.width
    }

    @objc private func stopTapped() { onStop() }
    @objc private func discardTapped() { onDiscard() }
}
