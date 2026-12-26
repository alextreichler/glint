import AppKit

/// How the camera looks in recordings.
struct CameraStyle: Equatable {
    enum Shape: String, CaseIterable { case circle, square, pentagon, hexagon }
    enum Border: String, CaseIterable {
        case none, line, blackLine, doubleLine, steel, wood, neon, wreath, blackHole, box, mirror
        var title: String {
            switch self {
            case .none: "None"
            case .line: "White Line"
            case .blackLine: "Black Line"
            case .doubleLine: "Double Line"
            case .steel: "Brushed Steel"
            case .wood: "Wood"
            case .neon: "Neon"
            case .wreath: "Wreath"
            case .blackHole: "Black Hole"
            case .box: "Cardboard Box"
            case .mirror: "Gilded Mirror"
            }
        }
        /// Room around the camera for the border, as a fraction of the whole picture's side.
        var inset: CGFloat {
            switch self {
            case .none: 0.005
            case .line, .blackLine: 0.03
            case .doubleLine: 0.05
            case .steel: 0.055
            case .wood: 0.065
            case .neon: 0.09
            case .wreath: 0.13
            case .blackHole: 0.2
            case .box: 0.17
            case .mirror: 0.12
            }
        }
    }
    enum Background: String, CaseIterable { case real, blur, midnight, ocean, sunset, image
        var title: String { self == .real ? "Real Background" : self == .image ? "My Image" : rawValue.capitalized }
    }

    var shape = Shape.circle
    var border = Border.none
    var background = Background.real
    var imagePath: String?

    static let sizes: ClosedRange<CGFloat> = 80...400
    static let zooms: ClosedRange<CGFloat> = 1...3
    nonisolated(unsafe) private static var framing: (size: CGFloat, zoom: CGFloat)?
    nonisolated(unsafe) private static var pendingSave: DispatchWorkItem?

    private static func stored(_ key: String, _ fallback: CGFloat, _ range: ClosedRange<CGFloat>) -> CGFloat {
        let v = UserDefaults.standard.double(forKey: key)
        return v > 0 ? min(max(v, range.lowerBound), range.upperBound) : fallback
    }
    private static var framingNow: (size: CGFloat, zoom: CGFloat) {
        get { framing ?? (stored("camera.size", 180, sizes), stored("camera.zoom", 1, zooms)) }
        set {
            guard framing == nil || newValue != framing! else { return }
            framing = newValue
            NotificationCenter.default.post(name: framingChanged, object: nil)
            // These change with every scroll event; write them once it settles.
            pendingSave?.cancel()
            let save = DispatchWorkItem { saveFraming() }
            pendingSave = save
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: save)
        }
    }
    static func saveFraming() {
        guard let f = framing else { return }
        UserDefaults.standard.set(Double(f.size), forKey: "camera.size")
        UserDefaults.standard.set(Double(f.zoom), forKey: "camera.zoom")
    }

    /// Width of the camera itself in points, without its border. Main thread only, like `zoom`.
    static var size: CGFloat {
        get { framingNow.size }
        set { framingNow.size = min(max(newValue, sizes.lowerBound), sizes.upperBound) }
    }
    /// How far the camera picture is zoomed in within its shape.
    static var zoom: CGFloat {
        get { framingNow.zoom }
        set { framingNow.zoom = min(max(newValue, zooms.lowerBound), zooms.upperBound) }
    }

    /// Posted when `size` or `zoom` changes; `changed` is for everything else.
    static let framingChanged = Notification.Name("GlintCameraFramingChanged")
    static let changed = Notification.Name("GlintCameraStyleChanged")

    static var current: CameraStyle {
        get {
            let d = UserDefaults.standard
            func value<T: RawRepresentable>(_ key: String, _ fallback: T) -> T where T.RawValue == String {
                d.string(forKey: "camera.\(key)").flatMap(T.init) ?? fallback
            }
            return CameraStyle(shape: value("shape", .circle), border: value("border", .none),
                               background: value("background", .real), imagePath: d.string(forKey: "camera.image"))
        }
        set {
            let d = UserDefaults.standard
            d.set(newValue.shape.rawValue, forKey: "camera.shape")
            d.set(newValue.border.rawValue, forKey: "camera.border")
            d.set(newValue.background.rawValue, forKey: "camera.background")
            d.set(newValue.imagePath, forKey: "camera.image")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}

/// The shape, border and background choices as a menu, for the recording bar and the bubble itself.
@MainActor
final class CameraStyleMenu: NSObject, NSMenuDelegate {
    static let shared = CameraStyleMenu()

    private struct Choice { let isOn: (CameraStyle) -> Bool; let apply: (inout CameraStyle) -> Void }

    func add(to menu: NSMenu) {
        menu.autoenablesItems = false
        menu.delegate = self
        menu.addItem(.sectionHeader(title: "Size (scroll over the camera)"))
        for (name, size) in [("Small", 120), ("Medium", 180), ("Large", 280)] as [(String, CGFloat)] {
            add(name, Choice(isOn: { _ in CameraStyle.size == size }, apply: { _ in CameraStyle.size = size }), to: menu)
        }
        menu.addItem(.sectionHeader(title: "Zoom (Option-scroll)"))
        for (name, zoom) in [("1×", 1), ("1.5×", 1.5), ("2×", 2)] as [(String, CGFloat)] {
            add(name, Choice(isOn: { _ in abs(CameraStyle.zoom - zoom) < 0.01 }, apply: { _ in CameraStyle.zoom = zoom }), to: menu)
        }
        section("Shape", CameraStyle.Shape.allCases, \.shape, in: menu) { $0.rawValue.capitalized }
        section("Border", CameraStyle.Border.allCases, \.border, in: menu) { $0.title }
        section("Background", CameraStyle.Background.allCases, \.background, in: menu) { $0.title }
        menuNeedsUpdate(menu)
    }

    private func section<T: Equatable>(_ title: String, _ values: [T], _ path: WritableKeyPath<CameraStyle, T>,
                                       in menu: NSMenu, name: (T) -> String) {
        menu.addItem(.sectionHeader(title: title))
        for v in values {
            add(name(v), Choice(isOn: { $0[keyPath: path] == v }, apply: { $0[keyPath: path] = v }), to: menu)
        }
    }

    private func add(_ title: String, _ choice: Choice, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = choice
        menu.addItem(item)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let style = CameraStyle.current
        for item in menu.items {
            guard let c = item.representedObject as? Choice else { continue }
            item.state = c.isOn(style) ? .on : .off
            if item.title == CameraStyle.Background.image.title {
                item.isEnabled = style.imagePath != nil
                item.toolTip = style.imagePath ?? "Choose an image in Settings first"
            }
        }
    }

    @objc private func pick(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? Choice else { return }
        var s = CameraStyle.current
        c.apply(&s)
        CameraStyle.current = s
    }
}

// MARK: - Artwork

extension CameraStyle.Shape {
    /// Corners on a circle around the centre of `r`; none for the circle itself.
    func corners(in r: CGRect) -> [CGPoint] {
        switch self {
        case .circle: return []
        case .square: return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                              CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        case .pentagon: return Self.polygon(5, in: r)
        case .hexagon: return Self.polygon(6, in: r)
        }
    }

    static func polygon(_ n: Int, in r: CGRect, scale: CGFloat = 1, turn: CGFloat = 0) -> [CGPoint] {
        (0..<n).map { i in
            let a = .pi / 2 + turn + CGFloat(i) * 2 * .pi / CGFloat(n), d = r.width / 2 * scale
            return CGPoint(x: r.midX + cos(a) * d, y: r.midY + sin(a) * d)
        }
    }

    func path(in r: CGRect) -> CGPath {
        if self == .circle { return CGPath(ellipseIn: r, transform: nil) }
        let c = corners(in: r), p = CGMutablePath()
        p.move(to: CGPoint(x: (c[0].x + c[c.count - 1].x) / 2, y: (c[0].y + c[c.count - 1].y) / 2))
        for i in c.indices { p.addArc(tangent1End: c[i], tangent2End: c[(i + 1) % c.count], radius: r.width * 0.07) }
        p.closeSubpath()
        return p
    }
}

/// Border pictures, drawn once per style. `back` goes behind the camera, `front` over it.
struct BorderArt {
    var back: CGImage?
    var front: CGImage?
    /// Black hole only: a glow whose colours, `swirl`, turn slowly.
    var glow: CGImage?
    var swirl: CGImage?
    let mask: CGImage

    private static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [r, g, b, a])!
    }

    private static func draw(_ side: Int, _ body: (CGContext) -> Void) -> CGImage {
        let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        body(c)
        return c.makeImage()!
    }

    init(style: CameraStyle, side: Int) {
        let s = CGFloat(side), all = CGRect(x: 0, y: 0, width: s, height: s)
        let rect = all.insetBy(dx: s * style.border.inset, dy: s * style.border.inset)
        let path = style.shape.path(in: rect)
        mask = Self.draw(side) { c in c.setFillColor(Self.rgb(1, 1, 1)); c.addPath(path); c.fillPath() }
        switch style.border {
        case .none: break
        case .line, .blackLine:
            let v: CGFloat = style.border == .line ? 1 : 0.07
            front = Self.draw(side) { c in
                c.setShadow(offset: .zero, blur: s * 0.012, color: Self.rgb(0, 0, 0, 0.5))
                c.setStrokeColor(Self.rgb(v, v, v)); c.setLineWidth(s * 0.022); c.addPath(path); c.strokePath()
            }
        case .doubleLine:
            front = Self.draw(side) { c in
                c.setShadow(offset: .zero, blur: s * 0.012, color: Self.rgb(0, 0, 0, 0.5))
                c.setStrokeColor(Self.rgb(1, 1, 1)); c.setLineWidth(s * 0.055); c.addPath(path); c.strokePath()
                c.setShadow(offset: .zero, blur: 0, color: nil)
                c.setStrokeColor(Self.rgb(0.16, 0.17, 0.2)); c.setLineWidth(s * 0.022); c.addPath(path); c.strokePath()
            }
        case .steel: front = Self.draw(side) { Self.steel($0, path, s) }
        case .wood: front = Self.draw(side) { Self.wood($0, path, s) }
        case .neon:
            front = Self.draw(side) { c in
                for (w, blur, a) in [(0.02, 0.075, 0.9), (0.02, 0.035, 1), (0.018, 0.012, 1)] as [(CGFloat, CGFloat, CGFloat)] {
                    c.setShadow(offset: .zero, blur: s * blur, color: Self.rgb(0.1, 0.75, 1, a))
                    c.setStrokeColor(Self.rgb(0.35, 0.88, 1)); c.setLineWidth(s * w); c.addPath(path); c.strokePath()
                }
                c.setShadow(offset: .zero, blur: 0, color: nil)
                c.setStrokeColor(Self.rgb(0.93, 1, 1)); c.setLineWidth(s * 0.008); c.addPath(path); c.strokePath()
            }
        case .wreath: front = Self.draw(side) { Self.wreath($0, path, s) }
        case .blackHole:
            glow = Self.draw(side) { Self.glow($0, path, s) }
            swirl = Self.draw(side) { Self.swirl($0, s) }
            front = Self.draw(side) { c in
                c.setStrokeColor(Self.rgb(0, 0, 0)); c.setLineWidth(s * 0.03); c.addPath(path); c.strokePath()
                c.setShadow(offset: .zero, blur: s * 0.02, color: Self.rgb(1, 0.75, 0.4))
                c.setStrokeColor(Self.rgb(1, 0.95, 0.85)); c.setLineWidth(s * 0.007)
                c.addPath(style.shape.path(in: rect.insetBy(dx: -s * 0.014, dy: -s * 0.014))); c.strokePath()
            }
        case .box:
            back = Self.draw(side) { Self.box($0, style.shape, rect, s) }
            front = Self.draw(side) { c in      // shade inside the opening
                c.addPath(path); c.clip()
                c.setShadow(offset: .zero, blur: s * 0.03, color: Self.rgb(0.1, 0.05, 0, 0.8))
                c.setStrokeColor(Self.rgb(0.42, 0.29, 0.16)); c.setLineWidth(s * 0.012); c.addPath(path); c.strokePath()
            }
        case .mirror: front = Self.draw(side) { Self.mirror($0, path, rect, s) }
        }
    }

    /// Evenly spaced points along a path, with the direction pointing away from the centre.
    private static func walk(_ path: CGPath, step: CGFloat, centre: CGPoint) -> [(CGPoint, CGFloat)] {
        var points: [CGPoint] = []
        path.flattened(threshold: 0.2).applyWithBlock { e in
            if e.pointee.type != .closeSubpath { points.append(e.pointee.points[0]) }
        }
        if let f = points.first { points.append(f) }
        var out: [(CGPoint, CGFloat)] = [], left: CGFloat = 0
        for (a, b) in zip(points, points.dropFirst()) {
            let len = hypot(b.x - a.x, b.y - a.y)
            guard len > 0 else { continue }
            var n = CGPoint(x: (b.y - a.y) / len, y: (a.x - b.x) / len)
            if n.x * (a.x - centre.x) + n.y * (a.y - centre.y) < 0 { n = CGPoint(x: -n.x, y: -n.y) }
            var d = left
            while d < len {
                out.append((CGPoint(x: a.x + (b.x - a.x) * d / len, y: a.y + (b.y - a.y) * d / len), atan2(n.y, n.x)))
                d += step
            }
            left = d - len
        }
        return out
    }

    /// A frame `width` wide along `path`, with a drop shadow, filled by `fill`.
    private static func frame(_ c: CGContext, _ path: CGPath, _ s: CGFloat, width: CGFloat, edge: CGColor, fill: () -> Void) {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -s * 0.004), blur: s * 0.016, color: rgb(0, 0, 0, 0.55))
        c.setStrokeColor(edge); c.setLineWidth(width); c.addPath(path); c.strokePath()
        c.restoreGState()
        c.saveGState()
        c.setLineWidth(width - s * 0.007); c.addPath(path); c.replacePathWithStrokedPath(); c.clip()
        fill()
        c.restoreGState()
    }

    private static func steel(_ c: CGContext, _ path: CGPath, _ s: CGFloat) {
        frame(c, path, s, width: s * 0.075, edge: rgb(0.27, 0.29, 0.32)) {
            let g = CGGradient(colorsSpace: space, colors: [rgb(0.93, 0.94, 0.96), rgb(0.6, 0.62, 0.66), rgb(0.88, 0.89, 0.91), rgb(0.5, 0.52, 0.56), rgb(0.8, 0.82, 0.85)] as CFArray,
                               locations: [0, 0.28, 0.5, 0.75, 1])!
            c.drawLinearGradient(g, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
            c.setLineWidth(s * 0.0016)
            for i in 0..<Int(s / 2) {       // brush marks
                let v: CGFloat = i * 7919 % 13 < 6 ? 1 : 0.2
                c.setStrokeColor(rgb(v, v, v, 0.05 + CGFloat(i * 104729 % 7) * 0.015))
                c.move(to: CGPoint(x: 0, y: CGFloat(i) * 2)); c.addLine(to: CGPoint(x: s, y: CGFloat(i) * 2)); c.strokePath()
            }
        }
        c.setStrokeColor(rgb(1, 1, 1, 0.55)); c.setLineWidth(s * 0.004); c.addPath(path); c.strokePath()
    }

    private static func wood(_ c: CGContext, _ path: CGPath, _ s: CGFloat) {
        let width = s * 0.095
        frame(c, path, s, width: width, edge: rgb(0.22, 0.13, 0.07)) {
            // Nested strokes, widest first, leave a band of each colour: grain running along the frame.
            for i in 0..<16 {
                let t = 1 - CGFloat(i) / 16, v = 0.82 + CGFloat(i * 7919 % 11) * 0.033
                c.setStrokeColor(rgb(0.56 * v, 0.36 * v, 0.2 * v)); c.setLineWidth(width * t); c.addPath(path); c.strokePath()
            }
            for (i, (p, out)) in walk(path, step: s * 0.021, centre: CGPoint(x: s / 2, y: s / 2)).enumerated() {
                let d = (CGFloat(i * 7919 % 17) / 16 - 0.5) * width * 0.8, l = s * (0.012 + CGFloat(i * 31 % 5) * 0.004)
                let q = CGPoint(x: p.x + cos(out) * d, y: p.y + sin(out) * d)
                c.setStrokeColor(rgb(0.25, 0.14, 0.07, 0.45)); c.setLineWidth(s * 0.0022)
                c.move(to: CGPoint(x: q.x + sin(out) * l, y: q.y - cos(out) * l)); c.addLine(to: CGPoint(x: q.x - sin(out) * l, y: q.y + cos(out) * l)); c.strokePath()
            }
        }
    }

    private static func wreath(_ c: CGContext, _ path: CGPath, _ s: CGFloat) {
        var seed: UInt64 = 7        // same wreath every time
        func random(_ r: ClosedRange<CGFloat>) -> CGFloat {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return r.lowerBound + CGFloat(seed >> 40) / CGFloat(1 << 24) * (r.upperBound - r.lowerBound)
        }
        let centre = CGPoint(x: s / 2, y: s / 2)
        c.setStrokeColor(rgb(0.2, 0.13, 0.07)); c.setLineWidth(s * 0.035); c.addPath(path); c.strokePath()
        c.setShadow(offset: CGSize(width: 0, height: -s * 0.003), blur: s * 0.008, color: rgb(0, 0, 0, 0.5))
        for layer in 0..<3 {
            for (p, out) in walk(path, step: s * 0.017, centre: centre) {
                let len = s * random(0.065...0.1), w = len * random(0.28...0.38), light = random(0.7...1.15) + CGFloat(layer) * 0.12
                c.saveGState()
                c.translateBy(x: p.x + cos(out) * s * 0.012, y: p.y + sin(out) * s * 0.012)
                c.rotate(by: out + .pi / 2 + [0.75, -0.75, 0.05][layer] + random(-0.3...0.3))
                let leaf = CGMutablePath()
                leaf.move(to: .zero)
                leaf.addQuadCurve(to: CGPoint(x: len, y: 0), control: CGPoint(x: len * 0.45, y: w))
                leaf.addQuadCurve(to: .zero, control: CGPoint(x: len * 0.45, y: -w))
                c.setFillColor(rgb(0.1 * light, 0.36 * light, 0.16 * light)); c.addPath(leaf); c.fillPath()
                c.setShadow(offset: .zero, blur: 0, color: nil)
                c.setStrokeColor(rgb(0.45, 0.68, 0.42, 0.5)); c.setLineWidth(s * 0.0015)
                c.move(to: .zero); c.addLine(to: CGPoint(x: len * 0.85, y: 0)); c.strokePath()
                c.restoreGState()
            }
        }
        for (p, out) in walk(path, step: s * 0.16, centre: centre) {
            for k in 0..<3 {
                let a = out + CGFloat(k) * 2.1, r = s * 0.013
                let q = CGPoint(x: p.x + cos(out) * s * 0.02 + cos(a) * r * 1.1, y: p.y + sin(out) * s * 0.02 + sin(a) * r * 1.1)
                c.setFillColor(rgb(0.78, 0.08, 0.1)); c.fillEllipse(in: CGRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2))
                c.setFillColor(rgb(1, 0.75, 0.75, 0.9)); c.fillEllipse(in: CGRect(x: q.x - r * 0.5, y: q.y + r * 0.1, width: r * 0.6, height: r * 0.6))
            }
        }
        // Bow at the bottom.
        c.translateBy(x: s / 2, y: path.boundingBox.minY)
        for m in [-1.0, 1.0] as [CGFloat] {
            let tail = CGMutablePath(), loop = CGMutablePath()
            tail.addLines(between: [.zero, CGPoint(x: m * s * 0.035, y: -s * 0.115), CGPoint(x: m * s * 0.055, y: -s * 0.092), CGPoint(x: m * s * 0.085, y: -s * 0.1)])
            tail.closeSubpath()
            loop.move(to: .zero)
            loop.addCurve(to: .zero, control1: CGPoint(x: m * s * 0.17, y: s * 0.11), control2: CGPoint(x: m * s * 0.17, y: -s * 0.09))
            c.setFillColor(rgb(0.62, 0.05, 0.08)); c.addPath(tail); c.fillPath()
            c.setFillColor(rgb(0.82, 0.09, 0.12)); c.addPath(loop); c.fillPath()
        }
        c.setFillColor(rgb(0.7, 0.06, 0.09)); c.fillEllipse(in: CGRect(x: -s * 0.02, y: -s * 0.018, width: s * 0.04, height: s * 0.036))
    }

    private static func glow(_ c: CGContext, _ path: CGPath, _ s: CGFloat) {
        c.setLineJoin(.round)
        for i in 0..<40 {
            let t = CGFloat(i) / 39
            c.setStrokeColor(rgb(1, 1, 1, 0.01 + 0.09 * t * t)); c.setLineWidth(s * (0.37 - 0.33 * t)); c.addPath(path); c.strokePath()
        }
        // The disc seen edge-on, reaching out past both sides.
        for i in 0..<30 {
            let t = CGFloat(i) / 29, w = s * (0.99 - 0.12 * t), h = s * (0.13 - 0.12 * t)
            c.setFillColor(rgb(1, 1, 1, 0.012 + 0.09 * t * t))
            c.fillEllipse(in: CGRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
        }
    }

    private static func swirl(_ c: CGContext, _ s: CGFloat) {
        let stops: [(CGFloat, [CGFloat])] = [(0, [1, 0.55, 0.15]), (0.12, [1, 0.93, 0.75]), (0.27, [1, 0.6, 0.2]), (0.45, [0.75, 0.22, 0.05]),
                                             (0.58, [0.95, 0.45, 0.12]), (0.7, [1, 0.8, 0.5]), (0.86, [0.6, 0.15, 0.06]), (1, [1, 0.55, 0.15])]
        c.setShouldAntialias(false)     // no seams between wedges
        c.translateBy(x: s / 2, y: s / 2)
        for i in 0..<720 {
            let t = CGFloat(i) / 720, k = stops.lastIndex { $0.0 <= t }!, (a, b) = (stops[k], stops[k + 1])
            let f = (t - a.0) / (b.0 - a.0), v = zip(a.1, b.1).map { $0 + ($1 - $0) * f }
            c.setFillColor(rgb(v[0], v[1], v[2]))
            c.move(to: .zero)
            c.addArc(center: .zero, radius: s, startAngle: t * 2 * .pi, endAngle: (t + 1.5 / 720) * 2 * .pi, clockwise: false)
            c.fillPath()
        }
    }

    private static func box(_ c: CGContext, _ shape: CameraStyle.Shape, _ rect: CGRect, _ s: CGFloat) {
        // A round opening gets an eight-sided box around it.
        let corners = shape == .circle ? CameraStyle.Shape.polygon(8, in: rect, scale: 1 / cos(.pi / 8), turn: .pi / 8) : shape.corners(in: rect)
        let depth = s * 0.125, centre = CGPoint(x: rect.midX, y: rect.midY)
        c.setFillColor(rgb(0.6, 0.43, 0.26)); c.addLines(between: corners); c.closePath(); c.fillPath()
        for i in corners.indices {
            let a = corners[i], b = corners[(i + 1) % corners.count], len = hypot(b.x - a.x, b.y - a.y)
            let u = CGPoint(x: (b.x - a.x) / len, y: (b.y - a.y) / len)
            var n = CGPoint(x: u.y, y: -u.x)
            let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            if n.x * (mid.x - centre.x) + n.y * (mid.y - centre.y) < 0 { n = CGPoint(x: -n.x, y: -n.y) }
            func at(_ along: CGFloat, _ out: CGFloat) -> CGPoint { CGPoint(x: a.x + u.x * along + n.x * out, y: a.y + u.y * along + n.y * out) }
            let taper = min(depth * 0.22, len * 0.2)
            let flap = CGMutablePath()
            flap.addLines(between: [at(0, 0), at(len, 0), at(len - taper, depth), at(taper, depth)])
            flap.closeSubpath()
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -s * 0.006), blur: s * 0.015, color: rgb(0, 0, 0, 0.45))
            let shade = 0.94 + 0.1 * n.y        // lit from above
            c.setFillColor(rgb(0.80 * shade, 0.61 * shade, 0.40 * shade)); c.addPath(flap); c.fillPath()
            c.restoreGState()
            c.saveGState()
            c.addPath(flap); c.clip()
            c.setStrokeColor(rgb(0.55, 0.38, 0.22, 0.22)); c.setLineWidth(s * 0.002)
            for x in stride(from: 0, to: len, by: s * 0.011) { c.move(to: at(x, 0)); c.addLine(to: at(x, depth)) }
            c.strokePath()
            // Packing tape across the middle of every other flap.
            if i % 2 == 0 {
                c.setFillColor(rgb(0.93, 0.84, 0.62, 0.75))
                let w = min(s * 0.05, len * 0.2)
                c.addLines(between: [at(len / 2 - w, 0), at(len / 2 + w, 0), at(len / 2 + w, depth), at(len / 2 - w, depth)]); c.closePath(); c.fillPath()
            }
            c.setStrokeColor(rgb(0.45, 0.31, 0.18)); c.setLineWidth(s * 0.007); c.move(to: at(0, 0)); c.addLine(to: at(len, 0)); c.strokePath()
            c.setStrokeColor(rgb(0.93, 0.78, 0.58)); c.setLineWidth(s * 0.004); c.move(to: at(taper, depth)); c.addLine(to: at(len - taper, depth)); c.strokePath()
            c.restoreGState()
        }
    }

    private static func mirror(_ c: CGContext, _ path: CGPath, _ rect: CGRect, _ s: CGFloat) {
        // Light catching the glass.
        c.saveGState()
        c.addPath(path); c.clip()
        for (x, w, a) in [(0.12, 0.13, 0.17), (0.3, 0.045, 0.13)] as [(CGFloat, CGFloat, CGFloat)] {
            let x0 = rect.minX + rect.width * x, d = rect.width * w, h = rect.height
            c.setFillColor(rgb(1, 1, 1, a))
            c.addLines(between: [CGPoint(x: x0, y: rect.minY), CGPoint(x: x0 + d, y: rect.minY), CGPoint(x: x0 + d + h * 0.6, y: rect.maxY), CGPoint(x: x0 + h * 0.6, y: rect.maxY)])
            c.closePath(); c.fillPath()
        }
        c.restoreGState()

        let gold = CGGradient(colorsSpace: space, colors: [rgb(0.98, 0.87, 0.55), rgb(0.76, 0.55, 0.2), rgb(1, 0.93, 0.68), rgb(0.6, 0.41, 0.13), rgb(0.88, 0.7, 0.34)] as CFArray,
                              locations: [0, 0.3, 0.5, 0.72, 1])!
        func gild(_ body: () -> Void) {
            c.saveGState(); body(); c.clip()
            c.drawLinearGradient(gold, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
            c.restoreGState()
        }
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -s * 0.005), blur: s * 0.02, color: rgb(0, 0, 0, 0.6))
        c.setStrokeColor(rgb(0.35, 0.23, 0.07)); c.setLineWidth(s * 0.095); c.addPath(path); c.strokePath()
        c.restoreGState()
        gild { c.setLineWidth(s * 0.085); c.addPath(path); c.replacePathWithStrokedPath() }
        c.setStrokeColor(rgb(0.4, 0.27, 0.08, 0.8)); c.setLineWidth(s * 0.042); c.addPath(path); c.strokePath()
        gild { c.setLineWidth(s * 0.033); c.addPath(path); c.replacePathWithStrokedPath() }
        for (p, _) in walk(path, step: s * 0.03, centre: CGPoint(x: s / 2, y: s / 2)) {
            let r = s * 0.008
            c.setFillColor(rgb(0.42, 0.28, 0.09)); c.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r * 1.25, width: r * 2, height: r * 2))
            c.setFillColor(rgb(1, 0.94, 0.72)); c.fillEllipse(in: CGRect(x: p.x - r * 0.8, y: p.y - r * 0.8, width: r * 1.6, height: r * 1.6))
        }
        // Shell crest at the top.
        let base = CGPoint(x: s / 2, y: path.boundingBox.maxY - s * 0.005)
        for i in [0, 4, 1, 3, 2] {
            let a = .pi / 2 + CGFloat(i - 2) * 0.5, l = s * (i == 2 ? 0.098 : 0.09), petal = CGMutablePath()
            let tip = CGPoint(x: base.x + cos(a) * l, y: base.y + sin(a) * l), side = CGPoint(x: -sin(a) * s * 0.034, y: cos(a) * s * 0.034)
            petal.move(to: base)
            petal.addQuadCurve(to: tip, control: CGPoint(x: (base.x + tip.x) / 2 + side.x, y: (base.y + tip.y) / 2 + side.y))
            petal.addQuadCurve(to: base, control: CGPoint(x: (base.x + tip.x) / 2 - side.x, y: (base.y + tip.y) / 2 - side.y))
            gild { c.addPath(petal) }
            c.setStrokeColor(rgb(0.38, 0.25, 0.07)); c.setLineWidth(s * 0.004); c.addPath(petal); c.strokePath()
        }
    }
}
