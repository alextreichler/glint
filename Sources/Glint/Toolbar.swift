import AppKit

/// Floating tool strip under the selection.
final class Toolbar: NSVisualEffectView {
    static let palette: [NSColor] = [.systemRed, .systemYellow, .systemGreen, .systemBlue, .white, .black]
    static let paletteKeys: [String] = ["1", "2", "3", "4", "5", "6"]

    private weak var owner: CaptureView?
    private var toolButtons: [Tool: NSButton] = [:]
    private var swatches: [Swatch] = []
    private let widthDot = WidthDot()

    init(owner: CaptureView) {
        self.owner = owner
        super.init(frame: .zero)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.masksToBounds = true

        let h: CGFloat = 36, b: CGFloat = 28
        var x: CGFloat = 6
        func add(_ v: NSView, width: CGFloat) {
            v.frame = NSRect(x: x, y: (h - v.frame.height) / 2, width: width, height: v.frame.height)
            addSubview(v)
            x += width + 2
        }
        func gap() { x += 8 }

        let tools: [(Tool, String, String)] = [
            (.arrow, "arrow.up.right", "Arrow (A) — Shift snaps to 45°"),
            (.text, "textformat", "Text (T) — Enter to finish, Shift+Enter for new line"),
            (.rect, "rectangle", "Rectangle (R) — Shift for square"),
            (.pen, "scribble", "Pen (P)"),
        ]
        for (tool, symbol, tip) in tools {
            let btn = button(symbol, tip, #selector(toolTapped(_:)))
            btn.tag = tool.rawValue
            toolButtons[tool] = btn
            add(btn, width: b)
        }
        gap()
        widthDot.frame.size = NSSize(width: 20, height: b)
        widthDot.toolTip = "Stroke / text size — scroll to change"
        add(widthDot, width: 20)
        for (i, c) in Self.palette.enumerated() {
            let s = Swatch(color: c) { [weak self] in self?.owner?.setColor(c) }
            s.frame.size = NSSize(width: 20, height: 20)
            s.toolTip = "Color (\(Self.paletteKeys[i]))"
            swatches.append(s)
            add(s, width: 20)
        }
        gap()
        add(button("arrow.uturn.backward", "Undo (⌘Z)", #selector(undoTapped)), width: b)
        gap()
        add(button("doc.on.doc", "Copy to clipboard (⌘C / Enter)", #selector(copyTapped)), width: b)
        add(button("square.and.arrow.down", "Save to \(SaveFolder.screenshots.available.lastPathComponent) (⌘S)", #selector(saveTapped)), width: b)
        add(button("xmark", "Cancel (Esc)", #selector(cancelTapped)), width: b)

        setFrameSize(NSSize(width: x + 4, height: h))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ symbol: String, _ tip: String, _ action: Selector) -> NSButton {
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(cfg)
            ?? NSImage()
        let btn = NSButton(image: img, target: self, action: action)
        btn.isBordered = false
        btn.imagePosition = .imageOnly
        btn.contentTintColor = .white
        btn.toolTip = tip
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.frame.size = NSSize(width: 28, height: 28)
        return btn
    }

    func refresh() {
        guard let owner else { return }
        for (tool, btn) in toolButtons {
            let on = owner.tool == tool
            btn.layer?.backgroundColor = on ? NSColor.controlAccentColor.cgColor : nil
        }
        for s in swatches { s.selected = s.color == owner.color }
        widthDot.color = owner.color
        widthDot.width = owner.currentLineWidth
    }

    @objc private func toolTapped(_ sender: NSButton) {
        guard let t = Tool(rawValue: sender.tag) else { return }
        owner?.setTool(t)
        window?.makeFirstResponder(owner)
    }
    @objc private func undoTapped() { owner?.undo() }
    @objc private func copyTapped() { owner?.copyResult() }
    @objc private func saveTapped() { owner?.saveResult() }
    @objc private func cancelTapped() { owner?.cancel() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class Swatch: NSView {
    let color: NSColor
    private let action: () -> Void
    var selected = false { didSet { if selected != oldValue { needsDisplay = true } } }

    init(color: NSColor, action: @escaping () -> Void) {
        self.color = color
        self.action = action
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 3, dy: 3)
        color.setFill()
        NSBezierPath(ovalIn: r).fill()
        NSColor(white: 1, alpha: selected ? 1 : 0.35).setStroke()
        let ring = NSBezierPath(ovalIn: selected ? bounds.insetBy(dx: 1, dy: 1) : r)
        ring.lineWidth = selected ? 2 : 1
        ring.stroke()
    }

    override func mouseDown(with event: NSEvent) { action() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Shows the current stroke width as a dot.
private final class WidthDot: NSView {
    var color: NSColor = .systemRed { didSet { needsDisplay = true } }
    var width: CGFloat = 4 { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let d = min(max(width, 2), bounds.width - 2)
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - d / 2, y: bounds.midY - d / 2, width: d, height: d)).fill()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
