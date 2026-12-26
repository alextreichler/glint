import AppKit

/// What a toolbar controls.
@MainActor
protocol DrawingOwner: NSView {
    var tool: Tool { get }
    var color: NSColor { get }
    var currentLineWidth: CGFloat { get }
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    var canClear: Bool { get }
    func setTool(_ t: Tool)
    func setColor(_ c: NSColor)
    func undo()
    func redo()
    func clear()
}

/// Floating strip of drawing tools, under a screenshot's selection or above the recording controls.
final class Toolbar: NSVisualEffectView {
    static let palette: [NSColor] = [.systemRed, .systemYellow, .systemGreen, .systemBlue, .white, .black]
    static let paletteNames = ["Red", "Yellow", "Green", "Blue", "White", "Black"]
    static let paletteKeys: [String] = ["1", "2", "3", "4", "5", "6"]

    private weak var owner: (any DrawingOwner)?
    private var toolButtons: [Tool: ToolButton] = [:]
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var clearButton: NSButton!
    private var swatches: [Swatch] = []
    private let widthDot = WidthDot()

    /// `buttons` (symbol, tooltip, action) follow the drawing tools.
    init(owner: any DrawingOwner, tools: [Tool], buttons: [(String, String, () -> Void)]) {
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

        let looks: [Tool: (String, String)] = [
            .arrow: ("arrow.up.right", "Arrow (A) — Shift snaps to 45°"),
            .text: ("textformat", "Text (T) — Enter to finish, Shift+Enter for new line"),
            .rect: ("rectangle", "Rectangle (R) — Shift for square"),
            .pen: ("scribble", "Pen (P)"),
            .redact: ("square.grid.3x3.fill", "Pixelate (B)"),
        ]
        for tool in tools {
            guard let (symbol, tip) = looks[tool] else { continue }
            let btn = button(symbol, tip) { [weak self] in
                guard let owner = self?.owner else { return }
                owner.setTool(tool)
                owner.window?.makeFirstResponder(owner)
            }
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
            s.toolTip = "\(Self.paletteNames[i]) (\(Self.paletteKeys[i]))"
            s.setAccessibilityLabel(Self.paletteNames[i])
            swatches.append(s)
            add(s, width: 20)
        }
        gap()
        undoButton = button("arrow.uturn.backward", "Undo (⌘Z)") { [weak self] in self?.owner?.undo() }
        redoButton = button("arrow.uturn.forward", "Redo (⇧⌘Z)") { [weak self] in self?.owner?.redo() }
        clearButton = button("trash", "Clear all drawings (Delete)") { [weak self] in self?.owner?.clear() }
        add(undoButton, width: b)
        add(redoButton, width: b)
        add(clearButton, width: b)
        gap()
        for (symbol, tip, action) in buttons { add(button(symbol, tip, action), width: b) }

        setFrameSize(NSSize(width: x + 4, height: h))
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ symbol: String, _ tip: String, _ action: @escaping () -> Void) -> ToolButton {
        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(cfg)
            ?? NSImage()
        let btn = ToolButton(image: img, target: nil, action: nil)
        btn.onPress = action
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
            btn.isOn = owner.tool == tool
        }
        undoButton.isEnabled = owner.canUndo
        redoButton.isEnabled = owner.canRedo
        clearButton.isEnabled = owner.canClear
        for s in swatches { s.selected = s.color == owner.color }
        widthDot.color = owner.color
        widthDot.width = owner.currentLineWidth
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Highlights under the pointer and while its tool is chosen.
private final class ToolButton: NSButton {
    var onPress: (() -> Void)? { didSet { target = self; action = #selector(pressed) } }
    @objc private func pressed() { onPress?() }
    var isOn = false { didSet { paint(); setAccessibilitySelected(isOn) } }
    private var isHovered = false { didSet { paint() } }
    override var isEnabled: Bool { didSet { paint() } }

    private func paint() {
        alphaValue = isEnabled ? 1 : 0.35
        layer?.backgroundColor = isOn ? NSColor.controlAccentColor.cgColor
            : isHovered && isEnabled ? NSColor(white: 1, alpha: 0.18).cgColor : nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

private final class Swatch: NSView {
    let color: NSColor
    private let action: () -> Void
    var selected = false { didSet { if selected != oldValue { needsDisplay = true; setAccessibilitySelected(selected) } } }

    init(color: NSColor, action: @escaping () -> Void) {
        self.color = color
        self.action = action
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    override func accessibilityPerformPress() -> Bool { action(); return true }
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
