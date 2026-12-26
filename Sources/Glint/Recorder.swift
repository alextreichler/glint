@preconcurrency import AVFoundation
import Accelerate
import ScreenCaptureKit

enum RecordingError: LocalizedError {
    case targetGone, noFrames, device(String)
    var errorDescription: String? {
        switch self {
        case .targetGone: "That window or display is no longer available."
        case .noFrames: "No video frames were received, so nothing was saved."
        case let .device(name): "Couldn't use “\(name)”."
        }
    }
}

/// Streams a ScreenCaptureKit filter into an H.264/AAC MP4. All writing happens on `queue`.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    static let fps = 60

    let url: URL
    /// Output size in pixels.
    let size: CGSize
    /// Width of the recorded region in points; `size.width / pointWidth` is output pixels per point.
    let pointWidth: CGFloat
    /// Called once, on the main queue, if recording ends by itself. Nil error: the user stopped it from the system UI.
    var onInterrupted: ((Error?) -> Void)?

    private let queue = DispatchQueue(label: "glint.recorder", qos: .userInitiated)
    private let filter: SCContentFilter
    private let config = SCStreamConfiguration()
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?

    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audio: AVAssetWriterInput?
    private var mixer: AudioMixer?
    private var micSession: AVCaptureSession?
    private let levelLock = NSLock()
    private var _micPeak: Float = 0
    private var _micStarted = false
    /// Whether the microphone, if there is one, has woken up.
    var isMicReady: Bool { micSession == nil || levelLock.withLock { _micStarted } }
    /// Loudest microphone sample (0...1) since this was last called; nil without a microphone.
    func takeMicPeak() -> Float? {
        guard micSession != nil else { return nil }
        return levelLock.withLock { defer { _micPeak = 0 }; return _micPeak }
    }

    private var latest: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var started = false
    private var stopped = false
    private var interrupted = false

    private let compositor: CameraCompositor?
    private let camera: Camera?
    private let drawing: BurnIn?
    private var drawnVersion = 0
    private let rectLock = NSLock()
    private var _cameraRect = CGRect.zero
    /// Where to burn in the camera, in output pixels from the bottom-left. Only used with `camera`.
    var cameraRect: CGRect {
        get { rectLock.withLock { _cameraRect } }
        set { rectLock.withLock { _cameraRect = newValue } }
    }

    /// - sourceRect: part of the display to record, in points from its top-left; nil records everything in `filter`.
    /// - camera: burned into each frame. Leave nil when the filter already captures the on-screen bubble.
    /// - drawing: burned into each frame while there is any.
    init(filter: SCContentFilter, sourceRect: CGRect?, systemAudio: Bool, microphone: AVCaptureDevice?,
         camera: Camera?, drawing: BurnIn?, url: URL) throws {
        self.filter = filter
        self.url = url
        self.camera = camera
        self.drawing = drawing
        compositor = camera == nil && drawing == nil ? nil : CameraCompositor()

        let points = sourceRect?.size ?? filter.contentRect.size
        pointWidth = points.width
        size = Self.outputSize(points: points, scale: CGFloat(filter.pointPixelScale))
        if let sourceRect { config.sourceRect = sourceRect }
        config.width = Int(size.width)
        config.height = Int(size.height)
        // A little under a frame: at exactly 1/60 s, jitter makes 120 and 240 Hz displays miss
        // the refresh they should use and wait for the next.
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.fps + 10))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.colorSpaceName = CGColorSpace.sRGB
        config.captureResolution = .best
        config.showsCursor = true
        config.ignoreShadowsSingleWindow = true
        config.queueDepth = 6
        config.capturesAudio = systemAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = AudioMixer.sampleRate
        config.channelCount = 2

        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let bitrate = min(max(size.width * size.height * CGFloat(Self.fps) * 0.045, 4_000_000), 24_000_000)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(bitrate),
                AVVideoExpectedSourceFrameRateKey: Self.fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoAllowFrameReorderingKey: false,      // less buffering, so fewer dropped frames
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ])
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: config.width,
            kCVPixelBufferHeightKey as String: config.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ])
        writer.add(video)
        super.init()

        if systemAudio || microphone != nil {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioMixer.sampleRate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 160_000,
            ])
            a.expectsMediaDataInRealTime = true
            writer.add(a)
            audio = a
        }
        if let microphone { micSession = try makeMicSession(microphone) }
    }

    /// Native pixels, scaled down to at most 4K (more can't be encoded at a steady 60 fps), with even sides.
    static func outputSize(points: CGSize, scale: CGFloat) -> CGSize {
        let w = points.width * scale, h = points.height * scale
        let k = min(1, 3840 / max(w, h), sqrt(3840 * 2160 / (w * h)))
        func even(_ v: CGFloat) -> CGFloat { max(2, (v * k / 2).rounded(.down) * 2) }
        return CGSize(width: even(w), height: even(h))
    }

    private func makeMicSession(_ device: AVCaptureDevice) throws -> AVCaptureSession {
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioMixer.sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        guard session.canAddInput(input), session.canAddOutput(output) else { throw RecordingError.device(device.localizedName) }
        session.addInput(input)
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        return session
    }

    /// Microphones can take a second to wake up, so do this ahead of `start`.
    func warmUp() {
        if let compositor { queue.async { compositor.warmUp() } }
        guard let micSession else { return }
        DispatchQueue.global(qos: .userInitiated).async { micSession.startRunning() }
    }

    func start() async throws {
        guard writer.startWriting() else { throw writer.error ?? RecordingError.noFrames }
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if config.capturesAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue) }
        stream = s
        try await s.startCapture()
        queue.async { [self] in
            guard !stopped else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now(), repeating: 1 / Double(Self.fps), leeway: .milliseconds(2))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
    }

    /// Finishes the file. Throws, leaving no file, if nothing was recorded.
    func stop() async throws {
        let end = Self.now
        try? await stream?.stopCapture()      // fails harmlessly if the stream already ended
        if let micSession { DispatchQueue.global().async { micSession.stopRunning() } }
        guard await finishInputs(at: end) else {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? RecordingError.noFrames
        }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? RecordingError.noFrames }
    }

    // MARK: - On `queue`

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    private func finishInputs(at end: CMTime) async -> Bool {
        let hasContent: Bool = await withCheckedContinuation { done in
            queue.async { [self] in
                timer?.cancel()
                timer = nil
                stopped = true
                done.resume(returning: started && writer.status == .writing)
            }
        }
        guard hasContent else { return false }
        // The screen only sends frames when it changes; repeat the last so a still ending keeps its length.
        async let v: Void = finish(video) { self.appendFrame(at: CMTimeSubtract(end, CMTime(value: 1, timescale: CMTimeScale(Self.fps)))) }
        async let a: Void = finish(audio) {
            if let audio = self.audio, audio.isReadyForMoreMediaData, let rest = self.mixer?.drain(upTo: end) { audio.append(rest) }
        }
        _ = await (v, a)
        await withCheckedContinuation { done in
            queue.async { [self] in
                if writer.status == .writing { writer.endSession(atSourceTime: CMTimeMaximum(end, lastPTS)) }
                done.resume()
            }
        }
        return true
    }

    /// Runs `last` on `queue` once `input` can take more, or after a second if it never can, then closes the input.
    private func finish(_ input: AVAssetWriterInput?, last: @escaping () -> Void) async {
        guard let input else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var finished = false                // only touched on `queue`
            let finish = {
                guard !finished else { return }
                finished = true
                last()
                input.markAsFinished()
                done.resume()
            }
            input.requestMediaDataWhenReady(on: queue) { if input.isReadyForMoreMediaData { finish() } }
            queue.asyncAfter(deadline: .now() + 1) { finish() }
        }
    }

    private func tick() {
        guard started, !stopped else { return }
        if writer.status == .failed { return interrupt(writer.error) }
        // While the screen is still, keep the camera and drawing moving. Frames arrive a little after their
        // timestamps, so stay behind the clock to leave room for the next one.
        if camera != nil || drawing.map({ $0.version != drawnVersion }) ?? false {
            let now = Self.now, ms = { CMTime(value: $0, timescale: 1000) }
            if !lastPTS.isValid || CMTimeSubtract(now, lastPTS) > ms(50) { appendFrame(at: CMTimeSubtract(now, ms(30))) }
        }
        // Stay half a second behind so late microphone buffers still make it in.
        if let audio, audio.isReadyForMoreMediaData,
           let chunk = mixer?.drain(upTo: CMTimeSubtract(Self.now, CMTime(value: 1, timescale: 2))) {
            audio.append(chunk)
        }
    }

    /// Appends the newest screen frame, with the camera and drawings burned in if there are any.
    private func appendFrame(at pts: CMTime) {
        guard let latest, !lastPTS.isValid || pts > lastPTS, video.isReadyForMoreMediaData else { return }
        var frame: CVPixelBuffer? = latest
        let version = drawing?.version ?? 0
        if let compositor {
            let burn = { [self] (marks: CVPixelBuffer?) in
                guard camera != nil || marks != nil else { return }       // nothing to add
                frame = nil
                guard let pool = adaptor.pixelBufferPool else { return }
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &frame)
                if let frame { compositor.render(screen: latest, drawing: marks, camera: camera?.latestFrame, rect: cameraRect, into: frame) }
            }
            if let drawing { drawing.read(burn) } else { burn(nil) }
        }
        guard let frame else { return }
        drawnVersion = version
        if adaptor.append(frame, withPresentationTime: pts) { lastPTS = pts }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopped, buffer.isValid else { return }
        switch type {
        case .screen:
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                                as? [[SCStreamFrameInfo: Any]])?.first,
                  let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
                  let frame = buffer.imageBuffer else { return }
            latest = frame
            let pts = buffer.presentationTimeStamp
            if !started {
                started = true
                writer.startSession(atSourceTime: pts)
                if audio != nil { mixer = AudioMixer(start: pts) }
            }
            appendFrame(at: pts)
        case .audio:
            guard let mixer, let samples = AudioMixer.stereoSamples(buffer) else { return }
            mixer.add(samples, at: buffer.presentationTimeStamp, from: .system)
        default:
            break
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !stopped, let samples = AudioMixer.stereoSamples(buffer) else { return }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        levelLock.withLock { _micPeak = max(_micPeak, peak); _micStarted = true }
        guard let mixer else { return }
        var pts = buffer.presentationTimeStamp
        if let clock = micSession?.synchronizationClock {
            pts = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        }
        mixer.add(samples, at: pts, from: .microphone)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let e = error as NSError
        let byUser = e.domain == SCStreamErrorDomain && e.code == SCStreamError.Code.userStopped.rawValue
        queue.async { if !self.stopped { self.interrupt(byUser ? nil : error) } }
    }

    private func interrupt(_ error: Error?) {
        guard !interrupted else { return }
        interrupted = true
        DispatchQueue.main.async { self.onInterrupted?(error) }
    }
}
