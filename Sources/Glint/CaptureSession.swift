import AppKit

final class OverlayWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = .screenSaver
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        isReleasedWhenClosed = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        setFrame(screen.frame, display: false)
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// One overlay window per display; only one can hold a selection at a time.
@MainActor
final class CaptureSession {
    private var windows: [OverlayWindow] = []
    private var views: [CaptureView] = []
    var onEnd: (() -> Void)?

    init(snapshots: [Snapshot]) {
        for snap in snapshots {
            let window = OverlayWindow(screen: snap.screen)
            let view = CaptureView(frame: NSRect(origin: .zero, size: snap.screen.frame.size), image: snap.image)
            window.contentView = view
            let scale = view.pixelScale
            view.onCancel = { [weak self] in self?.end() }
            view.onCopy = { [weak self] img in
                self?.end()
                Exporter.copyToClipboard(img, scale: scale)
            }
            view.onSave = { [weak self] img in
                self?.end()
                Exporter.saveToDesktop(img, scale: scale)
            }
            view.onBeginSelection = { [weak self] source in
                self?.views.forEach { if $0 !== source { $0.clearSelection() } }
            }
            windows.append(window)
            views.append(view)
        }
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        let mouse = NSEvent.mouseLocation
        let target = windows.firstIndex { $0.frame.contains(mouse) } ?? 0
        for (i, w) in windows.enumerated() where i != target { w.orderFrontRegardless() }
        windows[target].makeKeyAndOrderFront(nil)
        windows[target].makeFirstResponder(views[target])
        NSCursor.crosshair.set()
    }

    func end() {
        guard !windows.isEmpty else { return }
        for w in windows { w.orderOut(nil) }
        windows.removeAll()
        views.removeAll()
        NSApp.hide(nil)          // hand focus back to the previous app
        onEnd?()
    }
}
