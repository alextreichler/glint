import AppKit
import CoreVideo

/// Drawing on the screen during a recording: a clear layer over what's recorded, and its toolbar.
@MainActor
final class Drawing {
    private let overlay: DrawingPanel
    /// The marks as a picture. Recordings leave out Glint's own windows, so the recorder adds this instead.
    let burnIn: BurnIn
    var onToggle: ((Bool) -> Void)?
    private(set) var isActive = false
    /// False while the recorded window is hidden.
    var isShown = true { didSet { if isShown != oldValue { arrange() } } }

    private let view: DrawingView
    private let size: NSSize
    private weak var hud: NSPanel?
    private let bar: DrawingBar

    /// - region: what's recorded, on screen.
    /// - output: the video's pixels per point.
    init(region: NSRect, hud: NSPanel, output: CGFloat) {
        size = region.size
        self.hud = hud
        overlay = DrawingPanel(frame: region)
        burnIn = BurnIn(size: region.size, scale: output)
        view = DrawingView(frame: NSRect(origin: .zero, size: region.size))
        overlay.contentView = view
        bar = DrawingBar(owner: view)
        view.tools = bar.strip
        view.onDone = { [weak self] in self?.setActive(false) }
        view.onPaint = { [weak self] dirty in
            guard let self else { return }
            self.burnIn.paint(self.view.visibleMarks, in: dirty)
        }
        bar.onDone = { [weak self] in self?.setActive(false) }
    }

    func toggle() { setActive(!isActive) }

    private func setActive(_ on: Bool) {
        guard on != isActive, isShown || !on else { return }
        isActive = on
        if !on { view.commitText() }
        arrange()
        onToggle?(on)
    }

    /// Marks stay on screen after drawing ends, but clicks go through them.
    private func arrange() {
        let drawing = isActive && isShown
        overlay.isDrawing = drawing
        overlay.ignoresMouseEvents = !drawing
        if isShown && (isActive || !view.visibleMarks.isEmpty) { overlay.orderFrontRegardless() } else { overlay.orderOut(nil) }
        if drawing, let hud {
            bar.place(by: hud)
            overlay.makeKey()
            overlay.makeFirstResponder(view)
        } else {
            // Taking the keyboard and then closing hands it back to the app in front.
            if overlay.isKeyWindow { bar.makeKey() }
            bar.close(from: hud)
        }
    }

    /// Keeps the marks over a recorded window: they stay put from its top-left corner, and shrink
    /// like the video does if the window outgrows it.
    func follow(_ window: NSRect) {
        let k = max(1, window.width / size.width, window.height / size.height)
        let f = NSRect(x: window.minX, y: window.maxY - size.height * k, width: size.width * k, height: size.height * k)
        guard f != overlay.frame else { return }
        if f.size == overlay.frame.size { return overlay.setFrameOrigin(f.origin) }
        overlay.setFrame(f, display: true)
        view.setBoundsSize(size)
        view.needsDisplay = true
    }

    func close() {
        onToggle = nil
        isActive = false
        overlay.isDrawing = false
        bar.close(from: hud)
        overlay.orderOut(nil)
    }
}

/// Clear panel that takes the mouse and keyboard only while drawing.
final class DrawingPanel: RecordingPanel {
    var isDrawing = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        level = NSWindow.Level(NSWindow.Level.statusBar.rawValue - 1)      // under the controls and the camera
        hasShadow = false
        ignoresMouseEvents = true
        acceptsMouseMovedEvents = true
    }
    override var canBecomeKey: Bool { isDrawing }
}

/// The drawing tools, above the recording controls.
private final class DrawingBar: RecordingPanel {
    let strip: Toolbar
    var onDone: (() -> Void)?

    init(owner: DrawingView) {
        var done: () -> Void = {}
        strip = Toolbar(owner: owner, tools: [.pen, .arrow, .rect, .text], buttons: [("xmark", "Done (Esc) — drawings stay until cleared", { done() })])
        strip.blendingMode = .behindWindow
        super.init(frame: NSRect(origin: .zero, size: strip.frame.size))
        contentView = strip
        hasShadow = true
        becomesKeyOnlyIfNeeded = true
        done = { [weak self] in self?.onDone?() }
    }
    override var canBecomeKey: Bool { true }

    func place(by hud: NSPanel) {
        guard !isVisible, let area = hud.screen?.visibleFrame else { return }
        var y = hud.frame.maxY + 8
        if y + frame.height > area.maxY { y = hud.frame.minY - 8 - frame.height }
        setFrameOrigin(NSPoint(x: min(max(hud.frame.midX - frame.width / 2, area.minX + 8), area.maxX - frame.width - 8), y: y))
        hud.addChildWindow(self, ordered: .above)       // moves along with it
        orderFrontRegardless()
    }

    func close(from hud: NSPanel?) {
        hud?.removeChildWindow(self)
        orderOut(nil)
    }
}

final class DrawingView: NSView, DrawingOwner {
    weak var tools: Toolbar?
    var onDone: (() -> Void)?
    /// Told which area changed.
    var onPaint: ((NSRect) -> Void)?

    private(set) var tool = Tool.pen
    private(set) var color = NSColor.systemRed
    private(set) var currentLineWidth: CGFloat = 5
    private var marks = Marks() { didSet { tools?.refresh() } }
    private var current: Annotation?
    private var entry: TextEntry?
    private var scrolled: CGFloat = 0
    var canUndo: Bool { marks.canUndo }
    var canRedo: Bool { marks.canRedo }
    var canClear: Bool { !marks.isEmpty || entry != nil }
    /// Everything on screen, including what's still being drawn or typed.
    var visibleMarks: [Annotation] { marks.all + [current, entry?.annotation].compactMap { $0 } }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        for a in marks.all where a.bounds.intersects(dirtyRect) { a.draw() }
        current?.draw()
    }

    private func repaint(_ r: NSRect) {
        setNeedsDisplay(r)
        onPaint?(r)
    }

    // MARK: - Actions

    func setTool(_ t: Tool) {
        commitText()
        tool = t
        tools?.refresh()
    }

    func setColor(_ c: NSColor) {
        color = c
        entry?.setColor(c)
        tools?.refresh()
    }

    func undo() { commitText(); if let r = marks.undo() { repaint(r) } }
    func redo() { commitText(); if let r = marks.redo() { repaint(r) } }

    func clear() {
        commitText()
        marks.clear()
        repaint(bounds)
    }

    func commitText() {
        guard let entry else { return }
        self.entry = nil
        if let a = entry.annotation { marks.add(a); repaint(a.bounds) }
        entry.remove()
        tools?.refresh()
        window?.makeFirstResponder(self)
    }

    private func beginText(at p: NSPoint) {
        let e = TextEntry(at: p, in: self, below: nil, color: color, width: currentLineWidth, outlined: false)
        entry = e
        var last = NSRect.null
        e.onFinish = { [weak self] in self?.commitText() }
        e.onChange = { [weak self, weak e] in
            let now = e?.annotation?.bounds ?? .null
            self?.onPaint?(last.union(now))
            last = now
        }
        tools?.refresh()
    }

    // MARK: - Mouse and keyboard

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let p = convert(event.locationInWindow, from: nil)
        if entry != nil { return commitText() }          // click away just finishes the text
        switch tool {
        case .text: beginText(at: p)
        case .arrow: current = Annotation(kind: .arrow(p, p), color: color, width: currentLineWidth)
        case .rect: current = Annotation(kind: .rect(p, p), color: color, width: currentLineWidth)
        default: current = Annotation(kind: .pen([p]), color: color, width: currentLineWidth)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var c = current, c.extend(to: convert(event.locationInWindow, from: nil), constrained: event.modifierFlags.contains(.shift)) else { return }
        let before = current?.bounds ?? .null
        current = c
        repaint(before.union(c.bounds))
    }

    override func mouseUp(with event: NSEvent) {
        guard let c = current else { return }
        current = nil
        if c.isMeaningful { marks.add(c) }
        repaint(c.bounds)
    }

    override func scrollWheel(with event: NSEvent) {
        scrolled += event.scrollingDeltaY
        guard abs(scrolled) >= (event.hasPreciseScrollingDeltas ? 12 : 1) else { return }
        currentLineWidth = min(max(currentLineWidth + (scrolled > 0 ? 1 : -1), 1), 24)
        scrolled = 0
        tools?.refresh()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) { cursorUpdate(with: event) }
    override func cursorUpdate(with event: NSEvent) { (tool == .text ? NSCursor.iBeam : .crosshair).set() }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), window?.isKeyWindow == true, entry == nil,
              event.charactersIgnoringModifiers?.lowercased() == "z" else { return super.performKeyEquivalent(with: event) }
        if event.modifierFlags.contains(.shift) { redo() } else { undo() }
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
        switch (Int(event.keyCode), event.charactersIgnoringModifiers?.lowercased()) {
        case (53, _): onDone?()                          // esc
        case (51, _), (117, _): clear()                  // delete
        case (_, "a"): setTool(.arrow)
        case (_, "t"): setTool(.text)
        case (_, "r"): setTool(.rect)
        case (_, "p"): setTool(.pen)
        case let (_, c?):
            if let i = Toolbar.paletteKeys.firstIndex(of: c) { setColor(Toolbar.palette[i]) }
        default: break
        }
    }
}

/// The marks at the video's size, painted on the main thread and read by the recorder.
final class BurnIn: @unchecked Sendable {
    private let lock = NSLock()
    private let size: NSSize, scale: CGFloat
    private var buffer: CVPixelBuffer?
    private var isBlank = true
    private var _version = 0
    /// Changes with every repaint.
    var version: Int { lock.withLock { _version } }

    init(size: NSSize, scale: CGFloat) {
        self.size = size
        self.scale = scale
    }

    /// Hands over the picture, or nil if nothing is drawn. It isn't changed until `body` returns.
    func read(_ body: (CVPixelBuffer?) -> Void) { lock.withLock { body(isBlank ? nil : buffer) } }

    func paint(_ marks: [Annotation], in dirty: NSRect) {
        lock.withLock {
            defer { _version += 1 }
            let w = Int((size.width * scale).rounded()), h = Int((size.height * scale).rounded())
            if buffer == nil {
                CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
                if let buffer { fill(buffer, w, h, CGRect(x: 0, y: 0, width: w, height: h), []) }
            }
            let px = dirty.applying(CGAffineTransform(scaleX: scale, y: scale)).intersection(CGRect(x: 0, y: 0, width: w, height: h))
            if let buffer, !px.isEmpty { fill(buffer, w, h, px.integral, marks.filter { $0.bounds.intersects(dirty) }) }
            isBlank = marks.isEmpty
        }
    }

    private func fill(_ buffer: CVPixelBuffer, _ w: Int, _ h: Int, _ px: CGRect, _ marks: [Annotation]) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let c = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        c.clip(to: px)
        c.clear(px)
        c.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        for a in marks { a.draw(shadowScale: scale) }
        NSGraphicsContext.restoreGraphicsState()
    }
}
