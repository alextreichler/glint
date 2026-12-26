import AppKit
import QuartzCore

/// Views that only paint; mouse events fall through to the CaptureView.
class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The frozen screenshot, shown as layer contents (GPU-composited, never redrawn).
final class FrozenImageView: PassthroughView {
    let image: CGImage
    init(frame: NSRect, image: CGImage) {
        self.image = image
        super.init(frame: frame)
        let l = CALayer()
        l.contents = image
        l.contentsGravity = .resize
        layer = l            // layer-hosting: AppKit never redraws or replaces the contents
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
}

/// Dim mask, selection border, handles and size label as shape layers: moving the
/// selection only swaps paths, no CPU redraw of the full screen.
final class DimView: PassthroughView {
    private let dim = CAShapeLayer()
    private let border = CAShapeLayer()
    private let handles = CAShapeLayer()
    private let label = CATextLayer()
    private let labelFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    override init(frame: NSRect) {
        super.init(frame: frame)
        layer = CALayer()
        wantsLayer = true
        dim.fillRule = .evenOdd
        dim.fillColor = NSColor(white: 0, alpha: 0.45).cgColor
        border.fillColor = nil
        border.strokeColor = NSColor.controlAccentColor.cgColor
        border.lineWidth = 1
        handles.fillColor = NSColor.controlAccentColor.cgColor
        handles.strokeColor = NSColor.white.cgColor
        handles.lineWidth = 1
        label.font = labelFont
        label.fontSize = 11
        label.foregroundColor = NSColor.white.cgColor
        label.backgroundColor = NSColor(white: 0, alpha: 0.75).cgColor
        label.cornerRadius = 4
        label.alignmentMode = .center
        for l in [dim, border, handles, label] as [CALayer] { layer?.addSublayer(l) }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let s = window?.backingScaleFactor ?? 2
        for l in [dim, border, handles, label] as [CALayer] { l.contentsScale = s }
    }

    func update(selection: NSRect?, pixelSize: CGSize?, showHandles: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        dim.frame = bounds
        let p = CGMutablePath()
        p.addRect(bounds)
        guard let sel = selection, sel.width > 0, sel.height > 0 else {
            dim.path = p
            border.path = nil
            handles.path = nil
            label.isHidden = true
            return
        }
        p.addRect(sel)
        dim.path = p
        border.path = CGPath(rect: sel.insetBy(dx: -0.5, dy: -0.5), transform: nil)

        if showHandles {
            let hp = CGMutablePath()
            for h in Handle.all {
                let c = h.point(in: sel)
                hp.addEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
            }
            handles.path = hp
        } else {
            handles.path = nil
        }

        if let px = pixelSize {
            let text = "\(Int(px.width)) × \(Int(px.height))"
            label.string = text
            let w = ceil((text as NSString).size(withAttributes: [.font: labelFont]).width) + 12
            let h: CGFloat = 18
            var y = sel.maxY + 6
            if y + h > bounds.maxY { y = sel.maxY - h - 6 }
            let x = min(max(sel.minX, 4), bounds.maxX - w - 4)
            label.frame = CGRect(x: x, y: y, width: w, height: h)
            label.isHidden = false
        }
    }
}

/// Paints annotations, clipped to the selection.
final class CanvasView: PassthroughView {
    weak var owner: CaptureView?
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) { owner?.drawAnnotations(in: dirtyRect) }
}

struct Handle: Equatable {
    let dx: Int, dy: Int
    static let all: [Handle] = [(-1, -1), (0, -1), (1, -1), (-1, 0), (1, 0), (-1, 1), (0, 1), (1, 1)]
        .map { Handle(dx: $0.0, dy: $0.1) }

    func point(in r: NSRect) -> NSPoint {
        NSPoint(x: dx < 0 ? r.minX : dx == 0 ? r.midX : r.maxX,
                y: dy < 0 ? r.minY : dy == 0 ? r.midY : r.maxY)
    }

    var cursor: NSCursor {
        if dx == 0 { return .resizeUpDown }
        if dy == 0 { return .resizeLeftRight }
        return .crosshair
    }
}

final class CaptureView: NSView, NSTextViewDelegate {
    let image: CGImage
    var onCopy: ((CGImage) -> Void)?
    var onSave: ((CGImage) -> Void)?
    var onCancel: (() -> Void)?
    var onBeginSelection: ((CaptureView) -> Void)?

    private(set) var selection: NSRect?
    private var annotations: [Annotation] = []
    private var current: Annotation?

    private(set) var tool: Tool = .none
    private(set) var color: NSColor = .systemRed
    private var lineWidth: CGFloat = 4
    private var scrollAccumulator: CGFloat = 0

    private enum Drag {
        case none
        case creating(NSPoint)
        case moving(NSRect, NSPoint)
        case resizing(Handle, NSRect, NSPoint)
        case drawing
    }
    private var drag: Drag = .none

    private let imageView: FrozenImageView
    private let dimView: DimView
    private let canvas: CanvasView
    private var toolbar: Toolbar!
    private var textView: NSTextView?
    private var textTop: CGFloat = 0

    /// Pixels per point of the captured image.
    var pixelScale: CGFloat { CGFloat(image.width) / bounds.width }

    init(frame: NSRect, image: CGImage) {
        self.image = image
        imageView = FrozenImageView(frame: NSRect(origin: .zero, size: frame.size), image: image)
        dimView = DimView(frame: NSRect(origin: .zero, size: frame.size))
        canvas = CanvasView(frame: NSRect(origin: .zero, size: frame.size))
        super.init(frame: frame)
        wantsLayer = true
        for v in [imageView, dimView, canvas] as [NSView] {
            v.autoresizingMask = [.width, .height]
            addSubview(v)
        }
        canvas.owner = self
        canvas.wantsLayer = true
        toolbar = Toolbar(owner: self)
        toolbar.isHidden = true
        addSubview(toolbar)
        dimView.update(selection: nil, pixelSize: nil, showHandles: false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isFlipped: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }

    // MARK: - Public actions (also used by toolbar)

    func setTool(_ t: Tool) {
        commitText()
        tool = (t == tool) ? .none : t
        toolbar.refresh()
        refreshSelectionChrome()
    }

    func setColor(_ c: NSColor) {
        color = c
        textView?.textColor = c
        textView?.insertionPointColor = c
        toolbar.refresh()
    }

    func undo() {
        commitText()
        guard let last = annotations.popLast() else { return }
        canvas.setNeedsDisplay(last.bounds)
    }

    func copyResult() {
        commitText()
        if let img = render() { onCopy?(img) }
    }

    func saveResult() {
        commitText()
        if let img = render() { onSave?(img) }
    }

    func cancel() { onCancel?() }

    func clearSelection() {
        commitText()
        selection = nil
        drag = .none
        toolbar.isHidden = true
        refreshSelectionChrome()
        canvas.needsDisplay = true
    }

    // MARK: - Rendering

    func drawAnnotations(in dirty: NSRect) {
        guard let sel = selection, !annotations.isEmpty || current != nil else { return }
        NSBezierPath(rect: sel).addClip()
        for a in annotations where a.bounds.intersects(dirty) { a.draw() }
        current?.draw()
    }

    /// Crops the frozen frame to the selection and burns in annotations at native pixel density.
    func render() -> CGImage? {
        let sel = selection ?? bounds
        let scale = pixelScale
        let px = CGRect(x: sel.minX * scale, y: (bounds.height - sel.maxY) * scale,
                        width: sel.width * scale, height: sel.height * scale).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard px.width >= 1, px.height >= 1, let cropped = image.cropping(to: px) else { return nil }
        if annotations.isEmpty { return cropped }

        let space = cropped.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: cropped.width, height: cropped.height, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue) else { return cropped }
        ctx.interpolationQuality = .none
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: cropped.width, height: cropped.height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -px.minX / scale, y: -(bounds.height - px.maxY / scale))

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for a in annotations { a.draw() }
        NSGraphicsContext.restoreGraphicsState()
        return ctx.makeImage() ?? cropped
    }

    private func refreshSelectionChrome() {
        let showHandles: Bool
        switch drag {
        case .drawing: showHandles = false
        default: showHandles = tool == .none
        }
        let px = selection.map { CGSize(width: round($0.width * pixelScale), height: round($0.height * pixelScale)) }
        dimView.update(selection: selection, pixelSize: px, showHandles: showHandles)
    }

    private func layoutToolbar() {
        guard let s = selection, s.width > 0 else { toolbar.isHidden = true; return }
        let size = toolbar.frame.size
        let m: CGFloat = 8
        let x = min(max(s.midX - size.width / 2, m), bounds.width - size.width - m)
        var y = s.minY - size.height - m
        if y < m { y = s.maxY + m + 24 }                                    // above (clear of size label)
        if y + size.height > bounds.height - m { y = s.minY + m }          // inside, bottom
        toolbar.setFrameOrigin(NSPoint(x: x, y: y))
        toolbar.isHidden = false
    }

    // MARK: - Mouse

    private func clamp(_ p: NSPoint) -> NSPoint {
        NSPoint(x: min(max(p.x, 0), bounds.width), y: min(max(p.y, 0), bounds.height))
    }

    private func handle(at p: NSPoint, in sel: NSRect) -> Handle? {
        Handle.all.first { h in
            let c = h.point(in: sel)
            return abs(c.x - p.x) <= 8 && abs(c.y - p.y) <= 8
        }
    }

    private func aligned(_ r: NSRect) -> NSRect {
        backingAlignedRect(r.standardized, options: .alignAllEdgesNearest)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let p = convert(event.locationInWindow, from: nil)

        if textView != nil {
            commitText()
            if tool == .text { return }      // click away just finishes the text
        }

        if let sel = selection {
            if tool == .none || !sel.contains(p), let h = handle(at: p, in: sel) {
                drag = .resizing(h, sel, p)
                toolbar.isHidden = true
                return
            }
            if sel.contains(p) {
                switch tool {
                case .none:
                    drag = .moving(sel, p)
                    NSCursor.closedHand.set()
                    toolbar.isHidden = true
                case .text:
                    beginText(at: p)
                case .arrow:
                    current = Annotation(kind: .arrow(p, p), color: color, width: lineWidth); drag = .drawing
                case .rect:
                    current = Annotation(kind: .rect(p, p), color: color, width: lineWidth); drag = .drawing
                case .pen:
                    current = Annotation(kind: .pen([p]), color: color, width: lineWidth); drag = .drawing
                }
                return
            }
            // Don't throw away annotated work on a stray click outside.
            if !annotations.isEmpty { return }
        }

        onBeginSelection?(self)
        let start = clamp(p)
        drag = .creating(start)
        selection = NSRect(origin: start, size: .zero)
        toolbar.isHidden = true
        refreshSelectionChrome()
    }

    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        switch drag {
        case .none:
            return
        case let .creating(start):
            let q = clamp(p)
            selection = aligned(NSRect(x: min(start.x, q.x), y: min(start.y, q.y),
                                       width: abs(q.x - start.x), height: abs(q.y - start.y)))
            refreshSelectionChrome()
        case let .moving(orig, start):
            var r = orig.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            r.origin.x = min(max(r.minX, 0), bounds.width - r.width)
            r.origin.y = min(max(r.minY, 0), bounds.height - r.height)
            let old = selection
            selection = aligned(r)
            refreshSelectionChrome()
            if !annotations.isEmpty { canvas.setNeedsDisplay((old ?? r).union(r)) }
        case let .resizing(h, o, start):
            let d = NSPoint(x: p.x - start.x, y: p.y - start.y)
            var minX = o.minX, maxX = o.maxX, minY = o.minY, maxY = o.maxY
            if h.dx < 0 { minX += d.x } else if h.dx > 0 { maxX += d.x }
            if h.dy < 0 { minY += d.y } else if h.dy > 0 { maxY += d.y }
            let r = NSRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY))
                .intersection(bounds)
            let old = selection
            selection = aligned(r)
            refreshSelectionChrome()
            if !annotations.isEmpty { canvas.setNeedsDisplay((old ?? r).union(r)) }
        case .drawing:
            guard var c = current else { return }
            let before = c.bounds
            let shift = event.modifierFlags.contains(.shift)
            switch c.kind {
            case let .arrow(a, _): c.kind = .arrow(a, shift ? Self.snap45(from: a, to: p) : p)
            case let .rect(a, _): c.kind = .rect(a, shift ? Self.square(from: a, to: p) : p)
            case var .pen(pts):
                if let last = pts.last, hypot(last.x - p.x, last.y - p.y) < 1 { return }
                pts.append(p); c.kind = .pen(pts)
            case .text: break
            }
            current = c
            canvas.setNeedsDisplay(before.union(c.bounds))
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            drag = .none
            refreshSelectionChrome()
            updateCursor(at: convert(event.locationInWindow, from: nil))
        }
        switch drag {
        case .creating:
            if let s = selection, s.width < 3 || s.height < 3 {
                selection = nil
                toolbar.isHidden = true
            } else {
                layoutToolbar()
            }
        case .moving, .resizing:
            if let s = selection, s.width < 1 || s.height < 1 { selection = nil }
            layoutToolbar()
        case .drawing:
            if let c = current {
                if c.isMeaningful { annotations.append(c) }
                canvas.setNeedsDisplay(c.bounds)
            }
            current = nil
        case .none:
            break
        }
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: convert(event.locationInWindow, from: nil))
    }

    private func updateCursor(at p: NSPoint) {
        if !toolbar.isHidden && toolbar.frame.contains(p) { NSCursor.arrow.set(); return }
        if let sel = selection {
            if tool == .none || !sel.contains(p), let h = handle(at: p, in: sel) { h.cursor.set(); return }
            if sel.contains(p) {
                switch tool {
                case .none: NSCursor.openHand.set()
                case .text: NSCursor.iBeam.set()
                default: NSCursor.crosshair.set()
                }
                return
            }
        }
        NSCursor.crosshair.set()
    }

    override func scrollWheel(with event: NSEvent) {
        scrollAccumulator += event.scrollingDeltaY
        let step: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 1
        guard abs(scrollAccumulator) >= step else { return }
        lineWidth = min(max(lineWidth + (scrollAccumulator > 0 ? 1 : -1), 1), 24)
        scrollAccumulator = 0
        toolbar.refresh()
    }

    private static func snap45(from a: NSPoint, to b: NSPoint) -> NSPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        let angle = (atan2(dy, dx) / (.pi / 4)).rounded() * (.pi / 4)
        return NSPoint(x: a.x + cos(angle) * len, y: a.y + sin(angle) * len)
    }

    private static func square(from a: NSPoint, to b: NSPoint) -> NSPoint {
        let s = max(abs(b.x - a.x), abs(b.y - a.y))
        return NSPoint(x: a.x + (b.x >= a.x ? s : -s), y: a.y + (b.y >= a.y ? s : -s))
    }

    var currentLineWidth: CGFloat { lineWidth }

    // MARK: - Text

    private var textFont: NSFont { .systemFont(ofSize: 10 + lineWidth * 3, weight: .semibold) }

    private func beginText(at p: NSPoint) {
        let font = textFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let frame = NSRect(x: p.x, y: p.y - lineHeight / 2, width: 4, height: lineHeight)
        let tv = NSTextView(frame: frame)
        tv.font = font
        tv.textColor = color
        tv.insertionPointColor = color
        tv.drawsBackground = false
        tv.isRichText = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                 height: CGFloat.greatestFiniteMagnitude)
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = frame.size
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.typingAttributes = [.font: font, .foregroundColor: color]
        tv.wantsLayer = true
        tv.layer?.borderWidth = 1
        tv.layer?.borderColor = NSColor(white: 1, alpha: 0.6).cgColor
        tv.delegate = self
        textTop = frame.maxY
        textView = tv
        addSubview(tv, positioned: .below, relativeTo: toolbar)
        window?.makeFirstResponder(tv)
    }

    func textDidChange(_ notification: Notification) {
        guard let tv = textView else { return }
        tv.sizeToFit()
        // Grow downward from the click point, like a normal text box.
        tv.setFrameOrigin(NSPoint(x: tv.frame.minX, y: textTop - tv.frame.height))
    }

    func textView(_ tv: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) {
            if NSEvent.modifierFlags.contains(.shift) {
                tv.insertNewlineIgnoringFieldEditor(nil)
            } else {
                commitText()
            }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            commitText()
            return true
        }
        return false
    }

    private func commitText() {
        guard let tv = textView else { return }
        textView = nil
        let s = tv.string
        if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let font = tv.font {
            let attr = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: tv.textColor ?? color])
            let a = Annotation(kind: .text(attr, tv.frame), color: tv.textColor ?? color, width: lineWidth)
            annotations.append(a)
            canvas.setNeedsDisplay(a.bounds)
        }
        tv.removeFromSuperview()
        window?.makeFirstResponder(self)
    }

    // MARK: - Keyboard

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.command), window?.isKeyWindow == true else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "c": copyResult(); return true
        case "s": saveResult(); return true
        case "z" where textView == nil: undo(); return true
        case "a" where textView == nil:
            onBeginSelection?(self)
            selection = bounds
            refreshSelectionChrome()
            layoutToolbar()
            return true
        case "w", "q": cancel(); return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 53: cancel(); return                         // esc
        case 36, 76: copyResult(); return                 // return / enter
        case 123, 124, 125, 126:                          // arrows nudge selection
            nudge(event); return
        default: break
        }
        guard !event.modifierFlags.contains(.command) else { return super.keyDown(with: event) }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "a": setTool(.arrow)
        case "t": setTool(.text)
        case "r": setTool(.rect)
        case "p": setTool(.pen)
        case "v", "m": if tool != .none { setTool(tool) }
        case let c? where Toolbar.paletteKeys.contains(c):
            if let i = Toolbar.paletteKeys.firstIndex(of: c) { setColor(Toolbar.palette[i]) }
        default: super.keyDown(with: event)
        }
    }

    private func nudge(_ event: NSEvent) {
        guard var s = selection else { return }
        let step: CGFloat = event.modifierFlags.contains(.shift) ? 10 : 1 / pixelScale
        let resize = event.modifierFlags.contains(.option)
        switch Int(event.keyCode) {
        case 123: if resize { s.size.width -= step } else { s.origin.x -= step }
        case 124: if resize { s.size.width += step } else { s.origin.x += step }
        case 125: if resize { s.origin.y -= step; s.size.height += step } else { s.origin.y -= step }
        case 126: if resize { s.origin.y += step; s.size.height -= step } else { s.origin.y += step }
        default: break
        }
        guard s.width >= 1, s.height >= 1 else { return }
        selection = s.intersection(bounds)
        refreshSelectionChrome()
        layoutToolbar()
        if !annotations.isEmpty { canvas.needsDisplay = true }
    }
}
