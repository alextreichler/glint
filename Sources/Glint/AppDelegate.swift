import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey?
    private let capturer = ScreenCapturer()
    private var session: CaptureSession?
    private var capturing = false
    private var loginItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "Glint")

        let menu = NSMenu()
        let capture = NSMenuItem(title: "Capture Area", action: #selector(captureFromMenu), keyEquivalent: "2")
        capture.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(capture)
        menu.addItem(.separator())
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Glint", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        menu.delegate = self
        statusItem.menu = menu

        // ⌘⇧2 — free by default on macOS (3/4/5/6 are taken by the system).
        hotKey = HotKey(keyCode: kVK_ANSI_2, modifiers: cmdKey | shiftKey) { [weak self] in
            MainActor.assumeIsolated { self?.startCapture() }
        }

        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }

        // Warm the display cache so the first capture is as fast as later ones.
        Task { try? await capturer.refresh() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                Task { try? await self.capturer.refresh() }
            }
        }

        if CommandLine.arguments.contains("--capture") { startCapture() }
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
        guard session == nil, !capturing else { return }
        capturing = true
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
