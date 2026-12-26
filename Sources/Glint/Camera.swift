import AppKit
import AVFoundation
import CoreImage.CIFilterBuiltins
import Vision

/// Live camera feed, drawn in the current `CameraStyle`. Both the on-screen bubble and window
/// recordings use these same pictures, so what you see is what's recorded.
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    /// Called on the main queue with each finished picture.
    var onFrame: ((CVPixelBuffer) -> Void)?

    private let queue = DispatchQueue(label: "glint.camera", qos: .userInteractive)
    private let renderer = CameraRenderer()
    private let lock = NSLock()
    private var latest: CVPixelBuffer?
    private var style = CameraStyle.current
    private var zoom = CameraStyle.zoom
    private var observers: [NSObjectProtocol] = []

    /// The newest styled picture: square, with a transparent surround.
    var latestFrame: CVPixelBuffer? { lock.withLock { latest } }

    init(device: AVCaptureDevice) throws {
        super.init()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw RecordingError.device(device.localizedName) }
        session.sessionPreset = .high
        session.addInput(input)
        output.setSampleBufferDelegate(self, queue: queue)
        session.addOutput(output)
        observers = [
            NotificationCenter.default.addObserver(forName: CameraStyle.changed, object: nil, queue: nil) { [weak self] _ in
                let style = CameraStyle.current
                self?.queue.async { self?.style = style }
            },
            NotificationCenter.default.addObserver(forName: CameraStyle.framingChanged, object: nil, queue: nil) { [weak self] _ in
                let zoom = CameraStyle.zoom
                self?.queue.async { self?.zoom = zoom }
            },
        ]
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    /// Draw no larger than needed for a picture shown `pixels` wide.
    func fit(pixels: CGFloat) { queue.async { self.renderer.fit(pixels: pixels) } }

    func start() { queue.async { self.session.startRunning() } }
    func stop() { queue.async { self.session.stopRunning() } }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let frame = buffer.imageBuffer, let picture = renderer.render(frame, style: style, zoom: zoom) else { return }
        lock.withLock { latest = picture }
        DispatchQueue.main.async { self.onFrame?(picture) }
    }
}

/// Turns camera frames into styled pictures. Use from one thread at a time.
final class CameraRenderer {
    private static let sides = [480, 720, 960]
    private(set) var side = 960

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!
    private var pool: CVPixelBufferPool?
    private var art: (style: CameraStyle, side: Int)?
    private var mask = CIImage.empty()
    private var back: CIImage?, front: CIImage?, glow: CIImage?, swirl: CIImage?
    private var backdrop: CIImage?
    private var person: CIImage?
    private var personIsFresh = false
    private let people = VNSequenceRequestHandler()
    private let findPerson: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()

    init() { makePool() }

    private func makePool() {
        pool = nil
        CVPixelBufferPoolCreate(nil, nil, [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: side, kCVPixelBufferHeightKey: side,
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true,
        ] as CFDictionary, &pool)
    }

    /// Picks the smallest size that's still sharp when shown `pixels` wide.
    func fit(pixels: CGFloat) {
        let new = Self.sides.first { CGFloat($0) >= pixels } ?? Self.sides.last!
        guard new != side else { return }
        side = new
        makePool()
    }

    func render(_ frame: CVPixelBuffer, style: CameraStyle, zoom: CGFloat = 1) -> CVPixelBuffer? {
        if style.background == .real {
            person = nil
        } else if person == nil || !personIsFresh {
            // By far the slowest step, so each outline is used for two frames.
            try? people.perform([findPerson], on: frame)
            person = findPerson.results?.first.map { CIImage(cvPixelBuffer: $0.pixelBuffer) }
            personIsFresh = true
        } else {
            personIsFresh = false
        }
        return render(CIImage(cvPixelBuffer: frame), person: person, style: style, zoom: zoom)
    }

    /// `person` is white where the person is, at any resolution; nil keeps the real background.
    func render(_ frame: CIImage, person: CIImage?, style: CameraStyle, zoom: CGFloat = 1, time: Double = CACurrentMediaTime()) -> CVPixelBuffer? {
        prepare(style)
        guard let pool else { return nil }
        let s = CGFloat(side), all = CGRect(x: 0, y: 0, width: s, height: s)
        let hole = all.insetBy(dx: s * style.border.inset, dy: s * style.border.inset)

        // Fill the opening with the middle of the frame.
        func fit(_ i: CIImage, _ source: CGSize, zoom: CGFloat = 1) -> CIImage {
            let k = hole.width / min(source.width, source.height) * zoom
            // Zoom towards a little above the middle, where faces are.
            let up: CGFloat = zoom > 1 ? 0.6 : 0.5
            return i.transformed(by: CGAffineTransform(translationX: hole.midX - source.width * k / 2,
                                                       y: hole.minY + (hole.height - source.height * k) * up).scaledBy(x: k, y: k))
        }
        let size = frame.extent.size
        var picture = fit(frame, size, zoom: zoom)
        if let person, let behind = style.background == .blur
            ? picture.clampedToExtent().applyingGaussianBlur(sigma: s * 0.025).cropped(to: all) : backdrop.map({ fit($0, $0.extent.size) }) {
            let m = person.transformed(by: CGAffineTransform(scaleX: size.width / person.extent.width, y: size.height / person.extent.height))
            let blend = CIFilter.blendWithRedMask()
            blend.inputImage = picture
            blend.backgroundImage = behind
            blend.maskImage = fit(m, size, zoom: zoom)
            picture = blend.outputImage ?? picture
        }
        let cut = CIFilter.blendWithAlphaMask()
        cut.inputImage = picture.cropped(to: all)
        cut.backgroundImage = CIImage.empty()
        cut.maskImage = mask
        var image = cut.outputImage ?? picture

        if let glow, let swirl {
            let turn = CGAffineTransform(translationX: s / 2, y: s / 2).rotated(by: -time * 0.7).scaledBy(x: 1.5, y: 1.5).translatedBy(x: -s / 2, y: -s / 2)
            let light = CIFilter.blendWithAlphaMask()
            light.inputImage = swirl.transformed(by: turn).cropped(to: all)
            light.backgroundImage = CIImage.empty()
            light.maskImage = glow
            if let l = light.outputImage { image = image.composited(over: l) }
        }
        if let back { image = image.composited(over: back) }
        if let front { image = front.composited(over: image) }

        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        context.render(image.composited(over: CIImage(color: .clear).cropped(to: all)), to: out, bounds: all, colorSpace: space)
        return out
    }

    private func prepare(_ new: CameraStyle) {
        let old = art
        guard old == nil || old!.style != new || old!.side != side else { return }
        art = (new, side)
        if old?.style.shape != new.shape || old?.style.border != new.border || old?.side != side {
            let art = BorderArt(style: new, side: side)
            mask = CIImage(cgImage: art.mask)
            back = art.back.map { CIImage(cgImage: $0) }
            front = art.front.map { CIImage(cgImage: $0) }
            glow = art.glow.map { CIImage(cgImage: $0) }
            swirl = art.swirl.map { CIImage(cgImage: $0) }
        }
        if old?.style.background != new.background || old?.style.imagePath != new.imagePath { backdrop = Self.backdrop(new) }
    }

    private static func backdrop(_ style: CameraStyle) -> CIImage? {
        func gradient(_ top: CIColor, _ bottom: CIColor) -> CIImage? {
            let g = CIFilter.smoothLinearGradient()
            g.point0 = CGPoint(x: 0, y: 640); g.point1 = CGPoint(x: 160, y: 0)
            g.color0 = top; g.color1 = bottom
            return g.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: 640, height: 640))
        }
        switch style.background {
        case .real, .blur: return nil
        case .midnight: return gradient(CIColor(red: 0.13, green: 0.12, blue: 0.25), CIColor(red: 0.02, green: 0.02, blue: 0.06))
        case .ocean: return gradient(CIColor(red: 0.25, green: 0.75, blue: 0.85), CIColor(red: 0.05, green: 0.2, blue: 0.5))
        case .sunset: return gradient(CIColor(red: 0.35, green: 0.2, blue: 0.55), CIColor(red: 1, green: 0.55, blue: 0.35))
        case .image:
            // Decode small once, rather than scaling a full-size photo for every frame.
            guard let path = style.imagePath,
                  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: 1600,
                  ] as CFDictionary) else { return gradient(.gray, .black) }
            return CIImage(cgImage: small)
        }
    }
}

/// Floating panel that never takes focus and survives `NSApp.hide` (which ends a screenshot).
class RecordingPanel: NSPanel {
    init(frame: NSRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        canHide = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

/// Draggable camera picture; scroll or pinch to resize it, Option-scroll to zoom, right-click to change its look. Not mirrored: this is what viewers see.
final class CameraBubble: RecordingPanel {
    private var cameraSide: CGFloat
    private var chosenSize = CameraStyle.size
    /// What's being recorded. Resizing keeps the bubble inside it, unless it was dragged out.
    var container: () -> NSRect? = { nil }
    private var shown: CVPixelBuffer?       // keeps the picture out of the pool while it's on screen
    private var observers: [NSObjectProtocol] = []
    /// Told the bubble's width in pixels when it changes.
    var onResize: ((CGFloat) -> Void)? { didSet { onResize?(pixels) } }
    private var pixels: CGFloat { frame.width * (NSScreen.screens.map(\.backingScaleFactor).max() ?? 2) }

    /// `cameraFrame` is where the camera itself goes; the border extends beyond it.
    init(cameraFrame: NSRect) {
        cameraSide = cameraFrame.width
        super.init(frame: Self.frame(centre: NSPoint(x: cameraFrame.midX, y: cameraFrame.midY), side: cameraFrame.width))
        isMovableByWindowBackground = true
        hasShadow = false        // would be recomputed for every camera frame
        let view = NSView()
        view.layer = CALayer()
        view.layer?.contentsGravity = .resizeAspect
        view.wantsLayer = true
        let menu = NSMenu()
        CameraStyleMenu.shared.add(to: menu)
        view.menu = menu
        contentView = view
        observers = [CameraStyle.changed, CameraStyle.framingChanged].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restyle() }
            }
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func restyle() {
        if CameraStyle.size != chosenSize {
            chosenSize = CameraStyle.size
            cameraSide = chosenSize
        }
        var f = Self.frame(centre: NSPoint(x: frame.midX, y: frame.midY), side: cameraSide)
        if let c = container(), c.contains(frame), f.width <= c.width, f.height <= c.height {
            f.origin.x = min(max(f.minX, c.minX), c.maxX - f.width)
            f.origin.y = min(max(f.minY, c.minY), c.maxY - f.height)
        }
        guard f != frame else { return }
        setFrame(f, display: true)
        onResize?(pixels)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.momentumPhase == [] else { return }     // stop when the fingers do
        // macOS turns Shift-scroll sideways, but not Option-scroll.
        let d = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 8)
        if event.modifierFlags.contains(.option) { CameraStyle.zoom *= 1 + d * 0.005 } else { CameraStyle.size = cameraSide + d }
    }

    override func magnify(with event: NSEvent) { CameraStyle.size = cameraSide * (1 + event.magnification) }

    private static func frame(centre: NSPoint, side: CGFloat) -> NSRect {
        // Even, so changing the border doesn't nudge the centre.
        let half = (side / (1 - 2 * CameraStyle.current.border.inset) / 2).rounded()
        return NSRect(x: centre.x.rounded() - half, y: centre.y.rounded() - half, width: half * 2, height: half * 2)
    }

    func show(_ picture: CVPixelBuffer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentView?.layer?.contents = CVPixelBufferGetIOSurface(picture)?.takeUnretainedValue()
        CATransaction.commit()
        shown = picture
    }
}

/// Draws the camera picture onto a window's frames, which don't contain the bubble itself.
final class CameraCompositor {
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let space = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Compiles the GPU programs, which would otherwise stall the first frames.
    func warmUp() {
        func buffer() -> CVPixelBuffer? {
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            return b
        }
        guard let screen = buffer(), let out = buffer() else { return }
        render(screen: screen, drawing: buffer(), camera: buffer(), rect: CGRect(x: 8, y: 8, width: 32, height: 32), into: out)
    }

    /// `rect` is in output pixels, origin bottom-left.
    func render(screen: CVPixelBuffer, drawing: CVPixelBuffer?, camera: CVPixelBuffer?, rect: CGRect, into output: CVPixelBuffer) {
        var image = CIImage(cvPixelBuffer: screen)
        if let drawing {
            var marks = CIImage(cvPixelBuffer: drawing)
            if marks.extent != image.extent {
                marks = marks.transformed(by: CGAffineTransform(scaleX: image.extent.width / marks.extent.width, y: image.extent.height / marks.extent.height))
            }
            image = marks.composited(over: image).cropped(to: image.extent)
        }
        if let camera, rect.width > 0 {
            let cam = CIImage(cvPixelBuffer: camera), k = rect.width / cam.extent.width
            image = cam.transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: k, y: k))
                .composited(over: image).cropped(to: image.extent)
        }
        let bounds = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        context.render(image, to: output, bounds: bounds, colorSpace: space)
    }
}
