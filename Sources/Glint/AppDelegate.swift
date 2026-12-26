import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeys: [HotKey] = []
    private var captureItem: NSMenuItem!
    private let capturer = ScreenCapturer()
    private var session: CaptureSession?
    private var capturing = false
    private var loginItem: NSMenuItem!
    private let recording = RecordingController()
    private var recordItem: NSMenuItem!
    private var drawItem: NSMenuItem!
    private lazy var settings = SettingsWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = Self.menuBarIcon()

        let menu = NSMenu()
        captureItem = NSMenuItem(title: "Capture Area", action: #selector(captureFromMenu), keyEquivalent: "")
        menu.addItem(captureItem)
        recordItem = NSMenuItem(title: "Record Screen…", action: #selector(recordFromMenu), keyEquivalent: "")
        menu.addItem(recordItem)
        drawItem = NSMenuItem(title: "Draw on Screen", action: #selector(toggleDrawing), keyEquivalent: "")
        drawItem.isHidden = true
        menu.addItem(drawItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(showSettings), keyEquivalent: ","))
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Glint", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        menu.delegate = self
        statusItem.menu = menu

        registerShortcuts()
        NotificationCenter.default.addObserver(forName: Shortcut.changed, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerShortcuts() }
        }
        recording.onChange = { [weak self] in self?.recordingChanged() }
        recording.onCaptureError = { [weak self] in self?.showPermissionHelp($0) }

        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

        // Warm the display cache so the first capture is as fast as later ones.
        Task { try? await capturer.refresh() }
        // The first device lookup takes a noticeable moment; have it done before the recording bar opens.
        Task.detached(priority: .utility) { _ = (RecordSettings.microphones, RecordSettings.cameras) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { try? await self.capturer.refresh() }
            }
        }

        if CommandLine.arguments.contains("--capture") { startCapture() }
    }

    private func registerShortcuts() {
        hotKeys = []                    // release the old ones before claiming new ones
        Shortcut.refused = []
        for (i, action) in Shortcut.Action.allCases.enumerated() {
            let s = action.shortcut
            let item: NSMenuItem = [.screenshot: captureItem, .record: recordItem, .draw: drawItem][action]!
            item.keyEquivalent = s.menuKey
            item.keyEquivalentModifierMask = s.modifiers
            guard !Shortcut.isPaused else { continue }
            let key = HotKey(keyCode: s.keyCode, modifiers: s.carbonModifiers, id: UInt32(i + 1)) { [weak self] in
                MainActor.assumeIsolated {
                    switch action {
                    case .screenshot: self?.startCapture()
                    case .record: self?.toggleRecording()
                    case .draw: self?.toggleDrawing()
                    }
                }
            }
            if key.isRegistered { hotKeys.append(key) } else { Shortcut.refused.insert(action) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) { CameraStyle.saveFraming() }

    /// Template version of the app icon: viewfinder brackets + sparkle, tinted by the system.
    private static func menuBarIcon() -> NSImage {
        let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { r in
            let b = NSBezierPath()
            let lo: CGFloat = 2, hi: CGFloat = 16, len: CGFloat = 4.5
            for (x, y, dx, dy): (CGFloat, CGFloat, CGFloat, CGFloat) in [(lo, hi, 1, -1), (hi, hi, -1, -1), (lo, lo, 1, 1), (hi, lo, -1, 1)] {
                b.move(to: NSPoint(x: x, y: y + dy * len))
                b.line(to: NSPoint(x: x, y: y))
                b.line(to: NSPoint(x: x + dx * len, y: y))
            }
            b.lineWidth = 1.6
            b.lineCapStyle = .round
            b.lineJoinStyle = .round
            NSColor.black.set()
            b.stroke()
            let c = NSPoint(x: r.midX, y: r.midY), rad: CGFloat = 5, k: CGFloat = 0.9
            let star = NSBezierPath()
            star.move(to: NSPoint(x: c.x, y: c.y + rad))
            star.curve(to: NSPoint(x: c.x + rad, y: c.y), controlPoint1: NSPoint(x: c.x + k, y: c.y + k), controlPoint2: NSPoint(x: c.x + k, y: c.y + k))
            star.curve(to: NSPoint(x: c.x, y: c.y - rad), controlPoint1: NSPoint(x: c.x + k, y: c.y - k), controlPoint2: NSPoint(x: c.x + k, y: c.y - k))
            star.curve(to: NSPoint(x: c.x - rad, y: c.y), controlPoint1: NSPoint(x: c.x - k, y: c.y - k), controlPoint2: NSPoint(x: c.x - k, y: c.y - k))
            star.curve(to: NSPoint(x: c.x, y: c.y + rad), controlPoint1: NSPoint(x: c.x - k, y: c.y + k), controlPoint2: NSPoint(x: c.x - k, y: c.y + k))
            star.fill()
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Glint"
        return img
    }

    /// `open -a Glint` while running triggers a capture, so it can be bound from other tools.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        startCapture()
        return false
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func captureFromMenu() {
        // Let the menu finish closing so it isn't in the shot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.startCapture() }
    }

    @objc private func showSettings() { settings.show() }

    @objc private func recordFromMenu() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.toggleRecording() }
    }

    private func toggleRecording() {
        guard session == nil, !capturing else { return }
        recording.toggle()
    }

    @objc private func toggleDrawing() {
        guard session == nil else { return }
        recording.toggleDrawing()
    }

    private func recordingChanged() {
        drawItem.isHidden = !recording.isRecording
        recordItem.title = recording.isIdle ? "Record Screen…" : recording.isRecording ? "Stop Recording"
            : recording.isMakingGIF ? "Cancel GIF" : "Cancel Recording"
        statusItem.button?.image = recording.isRecording
            ? NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Glint, recording")
            : Self.menuBarIcon()
        statusItem.button?.contentTintColor = recording.isRecording ? .systemRed : nil
    }

    /// Quitting mid-recording saves it first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if recording.isIdle { return .terminateNow }
        // Deferred: cancelling the picker finishes synchronously, before AppKit is waiting for a reply.
        recording.finish { DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func startCapture() {
        guard session == nil, !capturing, !recording.isPicking else { return }
        capturing = true
        Toast.dismiss()
        Task {
            defer { capturing = false }
            do {
                let snaps = try await capturer.captureAll()
                let s = CaptureSession(snapshots: snaps)
                s.onEnd = { self.session = nil }
                session = s
                s.show()
            } catch {
                showPermissionHelp(error)
            }
        }
    }

    private func showPermissionHelp(_ error: Error) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Glint couldn't capture the screen"
        alert.informativeText = """
        \(error.localizedDescription)

        Grant Glint access in System Settings → Privacy & Security → Screen & System Audio Recording, \
        then relaunch Glint.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
