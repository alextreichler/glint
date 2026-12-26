import AppKit

/// The drawn marks and their undo history.
struct Marks {
    private(set) var all: [Annotation] = []
    private var past: [[Annotation]] = []
    private var future: [[Annotation]] = []
    var isEmpty: Bool { all.isEmpty }
    var canUndo: Bool { !past.isEmpty }
    var canRedo: Bool { !future.isEmpty }

    mutating func add(_ a: Annotation) { change(to: all + [a]) }
    /// Can be undone like any other change.
    mutating func clear() { if !all.isEmpty { change(to: []) } }

    private mutating func change(to new: [Annotation]) {
        past.append(all)
        future = []
        all = new
    }

    /// Undo and redo return the area to repaint, or nil if there was nothing to do.
    mutating func undo() -> NSRect? {
        guard let old = past.popLast() else { return nil }
        future.append(all)
        return swap(to: old)
    }

    mutating func redo() -> NSRect? {
        guard let next = future.popLast() else { return nil }
        past.append(all)
        return swap(to: next)
    }

    /// Every step adds marks to the end or removes them all, so the shorter list starts the longer one.
    private mutating func swap(to new: [Annotation]) -> NSRect {
        let (short, long) = new.count < all.count ? (new, all) : (all, new)
        all = new
        return long.dropFirst(short.count).reduce(.null) { $0.union($1.bounds) }
    }
}

extension Annotation {
    /// Follows the pointer while a mark is being drawn. False if nothing changed.
    mutating func extend(to p: NSPoint, constrained: Bool) -> Bool {
        switch kind {
        case let .arrow(a, _): kind = .arrow(a, constrained ? Self.snap45(from: a, to: p) : p)
        case let .rect(a, _): kind = .rect(a, constrained ? Self.square(from: a, to: p) : p)
        case let .redact(a, _, m, r): kind = .redact(a, constrained ? Self.square(from: a, to: p) : p, m, r)
        case var .pen(pts):
            if let last = pts.last, hypot(last.x - p.x, last.y - p.y) < 1 { return false }
            pts.append(p)
            kind = .pen(pts)
        case .text: return false
        }
        return true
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
}

/// Text being typed onto the screen. Enter or Esc finishes it, Shift+Enter starts a new line.
@MainActor
final class TextEntry: NSObject, NSTextViewDelegate {
    private let view: NSTextView
    private let top: CGFloat
    private let width: CGFloat
    private var color: NSColor
    /// Called when the text should be turned into a mark.
    var onFinish: (() -> Void)?
    var onChange: (() -> Void)?

    /// `outlined` shows a box around the text while it's typed.
    init(at p: NSPoint, in parent: NSView, below: NSView?, color: NSColor, width: CGFloat, outlined: Bool) {
        self.color = color
        self.width = width
        let font = NSFont.systemFont(ofSize: 10 + width * 3, weight: .semibold)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let frame = NSRect(x: p.x, y: p.y - lineHeight / 2, width: 4, height: lineHeight)
        let tv = NSTextView(frame: frame)
        view = tv
        top = frame.maxY
        super.init()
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
        let unlimited = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.containerSize = unlimited
        tv.isHorizontallyResizable = true
        tv.isVerticallyResizable = true
        tv.minSize = frame.size
        tv.maxSize = unlimited
        tv.typingAttributes = [.font: font, .foregroundColor: color]
        tv.wantsLayer = true
        if outlined {
            tv.layer?.borderWidth = 1
            tv.layer?.borderColor = NSColor(white: 1, alpha: 0.6).cgColor
        }
        tv.delegate = self
        parent.addSubview(tv, positioned: below == nil ? .above : .below, relativeTo: below)
        parent.window?.makeFirstResponder(tv)
    }

    func setColor(_ c: NSColor) {
        color = c
        view.textColor = c
        view.insertionPointColor = c
        onChange?()
    }

    /// The text so far, or nil if there's nothing to show.
    var annotation: Annotation? {
        guard !view.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let font = view.font else { return nil }
        let text = NSAttributedString(string: view.string, attributes: [.font: font, .foregroundColor: color])
        return Annotation(kind: .text(text, view.frame), color: color, width: width)
    }

    func remove() { view.removeFromSuperview() }

    func textDidChange(_ notification: Notification) {
        view.sizeToFit()
        // Grow downward from the click point, like a normal text box.
        view.setFrameOrigin(NSPoint(x: view.frame.minX, y: top - view.frame.height))
        onChange?()
    }

    func textView(_ tv: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)) where NSEvent.modifierFlags.contains(.shift): tv.insertNewlineIgnoringFieldEditor(nil)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)): onFinish?()
        default: return false
        }
        return true
    }
}
