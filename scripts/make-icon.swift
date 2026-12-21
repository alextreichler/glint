// Renders Resources/AppIcon.icns. Run: swift scripts/make-icon.swift
import AppKit

func star(_ c: CGPoint, _ r: CGFloat, pinch: CGFloat = 0.18) -> CGPath {
    let p = CGMutablePath()
    let k = r * pinch
    p.move(to: CGPoint(x: c.x, y: c.y + r))
    p.addQuadCurve(to: CGPoint(x: c.x + r, y: c.y), control: CGPoint(x: c.x + k, y: c.y + k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - r), control: CGPoint(x: c.x + k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x - r, y: c.y), control: CGPoint(x: c.x - k, y: c.y - k))
    p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + r), control: CGPoint(x: c.x - k, y: c.y + k))
    p.closeSubpath()
    return p
}

func render(_ size: Int) -> Data {
    let s = CGFloat(size) / 1024
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s, y: s)
    func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: r/255, green: g/255, blue: b/255, alpha: a) }

    // Body (macOS icon grid: 824pt squircle, centred, with drop shadow)
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bodyPath = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: rgb(0, 0, 0, 0.35))
    ctx.addPath(bodyPath); ctx.setFillColor(rgb(20, 20, 50)); ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bodyPath); ctx.clip()
    let bg = CGGradient(colorsSpace: cs, colors: [rgb(74, 58, 196), rgb(34, 26, 110), rgb(13, 12, 42)] as CFArray,
                        locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Soft glow behind the glint
    let glow = CGGradient(colorsSpace: cs, colors: [rgb(255, 214, 120, 0.55), rgb(255, 140, 90, 0.18), rgb(255, 120, 80, 0)] as CFArray,
                          locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 512), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 512), endRadius: 330, options: [])
    // Top sheen
    let sheen = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255, 0.14), rgb(255, 255, 255, 0)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 600), options: [])
    ctx.restoreGState()

    // Viewfinder brackets
    let inset: CGFloat = 230, len: CGFloat = 150, lw: CGFloat = 46
    let lo = inset, hi = 1024 - inset
    let brackets = CGMutablePath()
    for (x, y, dx, dy) in [(lo, hi, 1.0, -1.0), (hi, hi, -1.0, -1.0), (lo, lo, 1.0, 1.0), (hi, lo, -1.0, 1.0)] as [(CGFloat, CGFloat, CGFloat, CGFloat)] {
        brackets.move(to: CGPoint(x: x, y: y + dy * len))
        brackets.addLine(to: CGPoint(x: x, y: y))
        brackets.addLine(to: CGPoint(x: x + dx * len, y: y))
    }
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 18, color: rgb(140, 120, 255, 0.6))
    ctx.addPath(brackets)
    ctx.setStrokeColor(rgb(240, 238, 255)); ctx.setLineWidth(lw)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.strokePath()
    ctx.restoreGState()

    // The glint: big four-point star + small companion
    func drawStar(_ path: CGPath, glowBlur: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: glowBlur, color: rgb(255, 200, 110, 0.9))
        ctx.addPath(path); ctx.setFillColor(rgb(255, 220, 140)); ctx.fillPath()
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(path); ctx.clip()
        let b = path.boundingBox
        let g = CGGradient(colorsSpace: cs, colors: [rgb(255, 255, 255), rgb(255, 236, 170), rgb(255, 176, 84)] as CFArray,
                           locations: [0, 0.45, 1])!
        ctx.drawRadialGradient(g, startCenter: CGPoint(x: b.midX, y: b.midY), startRadius: 0,
                               endCenter: CGPoint(x: b.midX, y: b.midY), endRadius: b.width / 2, options: [])
        ctx.restoreGState()
    }
    drawStar(star(CGPoint(x: 500, y: 500), 190), glowBlur: 40)
    drawStar(star(CGPoint(x: 648, y: 650), 62, pinch: 0.2), glowBlur: 18)

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try! render(1024).write(to: root.appendingPathComponent("build/icon-preview.png"))
print(iconset.path)
