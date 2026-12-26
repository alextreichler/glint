import AppKit

/// Brief confirmation at the bottom of the screen. Click it to show the saved file.
@MainActor
enum Toast {
    private static var panel: RecordingPanel?
    private static var hide: DispatchWorkItem?

    static func show(_ text: String, symbol: String = "checkmark.circle.fill", reveal: URL? = nil) {
        dismiss()
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let icon = NSImageView(image: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .systemGreen
        let stack = NSStackView(views: [icon, label])
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 16)
        let size = stack.fittingSize
        let mouse = NSEvent.mouseLocation
        let area = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame

        let p = RecordingPanel(frame: NSRect(x: (area.midX - size.width / 2).rounded(), y: area.minY + 24, width: size.width, height: size.height))
        p.hasShadow = true
        let back = ToastView(frame: NSRect(origin: .zero, size: size))
        back.onClick = {
            if let reveal { NSWorkspace.shared.activateFileViewerSelecting([reveal]) }
            dismiss()
        }
        back.toolTip = reveal == nil ? nil : "Show in Finder"
        stack.frame = back.bounds
        back.addSubview(stack)
        p.contentView = back
        p.orderFrontRegardless()
        panel = p
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])

        let work = DispatchWorkItem {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.25; p.animator().alphaValue = 0 } completionHandler: {
                MainActor.assumeIsolated { if panel === p { dismiss() } }
            }
        }
        hide = work
        // Long enough to click when there's something to click.
        DispatchQueue.main.asyncAfter(deadline: .now() + (reveal == nil ? 1.2 : 2.5), execute: work)
    }

    /// Also called before a capture, so it's never in the shot.
    static func dismiss() {
        hide?.cancel()
        hide = nil
        panel?.orderOut(nil)
        panel = nil
    }
}

private final class ToastView: NSVisualEffectView {
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = frame.height / 2
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseUp(with event: NSEvent) { onClick?() }
}
