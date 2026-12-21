import AppKit

enum Tool: Int, CaseIterable {
    case none, arrow, text, rect, pen
}

/// A drawn mark, in overlay-view coordinates (points, origin bottom-left).
/// The same `draw()` is used on screen and when rendering the exported bitmap.
struct Annotation {
    enum Kind {
        case arrow(NSPoint, NSPoint)
        case rect(NSPoint, NSPoint)
        case pen([NSPoint])
        case text(NSAttributedString, NSRect)
    }

    var kind: Kind
    var color: NSColor
    var width: CGFloat

    var isMeaningful: Bool {
        switch kind {
        case let .arrow(a, b): return hypot(b.x - a.x, b.y - a.y) > 3
        case let .rect(a, b): return abs(b.x - a.x) > 2 && abs(b.y - a.y) > 2
        case let .pen(pts): return pts.count > 1
        case let .text(s, _): return s.length > 0
        }
    }

    /// Area touched by this mark, used for minimal invalidation.
    var bounds: NSRect {
        let pad = width * 4 + 4
        switch kind {
        case let .arrow(a, b), let .rect(a, b):
            return NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                .insetBy(dx: -pad, dy: -pad)
        case let .pen(pts):
            guard let f = pts.first else { return .zero }
            var r = NSRect(origin: f, size: .zero)
            for p in pts { r = r.union(NSRect(origin: p, size: .zero)) }
            return r.insetBy(dx: -pad, dy: -pad)
        case let .text(_, r):
            return r.insetBy(dx: -4, dy: -4)
        }
    }

    func draw() {
        color.set()
        switch kind {
        case let .arrow(a, b):
            Annotation.drawArrow(from: a, to: b, width: width)
        case let .rect(a, b):
            let r = NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
            let path = NSBezierPath(rect: r)
            path.lineWidth = width
            path.lineJoinStyle = .miter
            path.stroke()
        case let .pen(pts):
            guard let first = pts.first else { return }
            let path = NSBezierPath()
            path.move(to: first)
            for p in pts.dropFirst() { path.line(to: p) }
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        case let .text(s, r):
            // Extra width so rasterization differences never re-wrap a line.
            var rect = r
            rect.size.width += 1000
            s.draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }

    static func drawArrow(from a: NSPoint, to b: NSPoint, width: CGFloat) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 0.5 else { return }
        let ux = dx / len, uy = dy / len
        let headLen = min(len, 10 + width * 3)
        let headHalf = headLen * 0.55
        let base = NSPoint(x: b.x - ux * headLen, y: b.y - uy * headLen)

        let shaft = NSBezierPath()
        shaft.move(to: a)
        // Stop the shaft inside the head so the tip stays sharp.
        shaft.line(to: NSPoint(x: base.x + ux * headLen * 0.3, y: base.y + uy * headLen * 0.3))
        shaft.lineWidth = width
        shaft.lineCapStyle = .round
        shaft.stroke()

        let head = NSBezierPath()
        head.move(to: b)
        head.line(to: NSPoint(x: base.x - uy * headHalf, y: base.y + ux * headHalf))
        head.line(to: NSPoint(x: base.x + uy * headHalf, y: base.y - ux * headHalf))
        head.close()
        head.fill()
    }
}
