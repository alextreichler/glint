import AVFoundation
import VideoToolbox

/// Converts a recording to an animated GIF. Each frame stores only the pixels that changed, so
/// screen recordings come out far smaller than with ImageIO, and frames are written as they're
/// encoded, so memory use doesn't grow with length.
enum GIFExporter {
    static let fps = 15.0
    static let maxSide: CGFloat = 1200

    /// Runs off the main thread. Leaves no file behind if it throws or is cancelled.
    /// `progress` gets 0...1, on that same thread.
    static func export(_ video: URL, to url: URL, progress: (Double) -> Void = { _ in }) async throws {
        let asset = AVURLAsset(url: video)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw RecordingError.noFrames }
        let (size, duration) = (try await track.load(.naturalSize), try await asset.load(.duration).seconds)
        let k = min(1, maxSide / max(size.width, size.height))
        let w = max(1, Int((size.width * k).rounded())), h = max(1, Int((size.height * k).rounded()))

        // Decode in the video's own format; only the frames that are used get scaled and converted.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        var session: VTPixelTransferSession?, small: CVPixelBuffer?
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &small)
        guard let session, let small, reader.startReading() else { throw reader.error ?? RecordingError.noFrames }
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_DestinationTransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)

        do {
            let encoder = try GIFEncoder(url: url, width: w, height: h)
            var latest: CVPixelBuffer?
            var tick = 0
            // At each tick, show the newest frame that had appeared by then.
            func emit(before time: Double) throws {
                while Double(tick) / fps < time {
                    if let frame = latest {
                        guard VTPixelTransferSessionTransferImage(session, from: frame, to: small) == noErr else { throw RecordingError.noFrames }
                        try encoder.add(small, at: Double(tick) / fps)
                        latest = nil
                        progress(min(time / max(duration, 0.001), 1))
                    }
                    tick += 1
                }
            }
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                guard let frame = sample.imageBuffer else { continue }
                try emit(before: sample.presentationTimeStamp.seconds)
                latest = frame
            }
            if reader.status == .failed { throw reader.error ?? RecordingError.noFrames }
            try emit(before: max(duration, Double(tick + 1) / fps))
            try encoder.finish(at: duration)
        } catch {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}

private final class GIFEncoder {
    private static let transparent: UInt8 = 255
    /// Per-channel differences up to this are video compression noise, not changes.
    private static let tolerance = 6

    private let file: FileHandle
    private let width: Int, height: Int
    private var shown: [UInt8]                  // BGRA of what each pixel was last drawn from
    private var pending: (image: [UInt8], time: Double)?
    private var lzw = LZW()
    // Reused for every frame.
    private var changed: [Bool]
    private var bins = [Bin](repeating: Bin(), count: 32768)
    private var lookup = [UInt8](repeating: 0, count: 32768)
    private var indices: [UInt8]

    init(url: URL, width: Int, height: Int) throws {
        self.width = width
        self.height = height
        shown = [UInt8](repeating: 0, count: width * height * 4)
        changed = [Bool](repeating: false, count: width * height)
        indices = [UInt8](repeating: 0, count: width * height)
        try Data().write(to: url)
        file = try FileHandle(forWritingTo: url)
        var head = Array("GIF89a".utf8)
        head += Self.le(width) + Self.le(height) + [0x70, 0, 0]
        head += [0x21, 0xFF, 11] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0]     // loop forever
        try file.write(contentsOf: head)
    }

    private static func le(_ v: Int) -> [UInt8] { [UInt8(v & 255), UInt8(v >> 8 & 255)] }

    func add(_ frame: CVPixelBuffer, at time: Double) throws {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame)?.assumingMemoryBound(to: UInt8.self),
              CVPixelBufferGetWidth(frame) >= width, CVPixelBufferGetHeight(frame) >= height else { return }
        guard let image = encode(base, stride: CVPixelBufferGetBytesPerRow(frame), full: pending == nil) else { return }
        try flush(until: time)
        pending = (image, time)
    }

    func finish(at end: Double) throws {
        try flush(until: end)
        try file.write(contentsOf: [0x3B])
        try file.close()
    }

    /// A frame's delay is only known once the next one arrives.
    private func flush(until time: Double) throws {
        guard let p = pending else { return }
        // Rounding both ends to centiseconds, rather than the difference, avoids drift.
        let delay = min(max(Int((time * 100).rounded()) - Int((p.time * 100).rounded()), 2), 65535)
        try file.write(contentsOf: [0x21, 0xF9, 4, 0x05] + Self.le(delay) + [Self.transparent, 0] + p.image)
        pending = nil
    }

    /// Image block for the pixels that differ from what's shown; nil if none do.
    private func encode(_ src: UnsafePointer<UInt8>, stride: Int, full: Bool) -> [UInt8]? {
        var x0 = full ? 0 : width, x1 = full ? width - 1 : -1, y0 = full ? 0 : height, y1 = full ? height - 1 : -1
        shown.withUnsafeMutableBufferPointer { old in
            changed.withUnsafeMutableBufferPointer { changed in
                bins.withUnsafeMutableBufferPointer { bins in
                    changed.update(repeating: full)
                    bins.update(repeating: Bin())
                    for y in 0..<height {
                        let row = src + y * stride
                        for x in 0..<width {
                            let s = row + x * 4, i = y * width + x, o = i * 4
                            if !full {
                                if abs(Int(s[0]) - Int(old[o])) <= Self.tolerance, abs(Int(s[1]) - Int(old[o + 1])) <= Self.tolerance,
                                   abs(Int(s[2]) - Int(old[o + 2])) <= Self.tolerance { continue }
                                changed[i] = true
                                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                            }
                            old[o] = s[0]; old[o + 1] = s[1]; old[o + 2] = s[2]
                            bins[Self.bin(s)].add(s)
                        }
                    }
                }
            }
        }
        guard x1 >= 0 else { return nil }

        let palette = quantize()
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        indices.withUnsafeMutableBufferPointer { indices in
            changed.withUnsafeBufferPointer { changed in
                lookup.withUnsafeBufferPointer { lookup in
                    for y in 0..<h {
                        for x in 0..<w {
                            indices[y * w + x] = changed[(y + y0) * width + x + x0]
                                ? lookup[Self.bin(src + (y + y0) * stride + (x + x0) * 4)] : Self.transparent
                        }
                    }
                }
            }
        }
        var out: [UInt8] = [0x2C]
        out += Self.le(x0) + Self.le(y0) + Self.le(w) + Self.le(h) + [0x87] + palette
        indices.withUnsafeBufferPointer { lzw.encode(UnsafeBufferPointer(rebasing: $0[..<(w * h)]), into: &out) }
        return out
    }

    // MARK: Colours

    /// Pixels sharing the top 5 bits of each channel.
    private struct Bin {
        var n = 0, b = 0, g = 0, r = 0
        mutating func add(_ p: UnsafePointer<UInt8>) { n += 1; b += Int(p[0]); g += Int(p[1]); r += Int(p[2]) }
    }

    @inline(__always) private static func bin(_ p: UnsafePointer<UInt8>) -> Int {
        Int(p[2] >> 3) << 10 | Int(p[1] >> 3) << 5 | Int(p[0] >> 3)
    }

    /// Median cut of `bins` to 255 colours, leaving one index for transparency. Fills in `lookup`.
    private func quantize() -> [UInt8] {
        struct Box { var range: Range<Int>; var shift: Int; var score: Int }
        var used = bins.indices.filter { bins[$0].n > 0 }
        func box(_ r: Range<Int>) -> Box {
            var lo = [31, 31, 31], hi = [0, 0, 0], n = 0
            for id in used[r] {
                n += bins[id].n
                for c in 0..<3 { let v = id >> (c * 5) & 31; lo[c] = min(lo[c], v); hi[c] = max(hi[c], v) }
            }
            let c = (0..<3).max { hi[$0] - lo[$0] < hi[$1] - lo[$1] }!
            // Square root, so big flat backgrounds don't take all the colours.
            return Box(range: r, shift: c * 5, score: r.count < 2 ? 0 : Int(Double(n).squareRoot() * 16) * (hi[c] - lo[c]))
        }
        var boxes = [box(0..<used.count)]
        while boxes.count < 255, let i = boxes.indices.max(by: { boxes[$0].score < boxes[$1].score }), boxes[i].score > 0 {
            let b = boxes[i]
            used[b.range].sort { $0 >> b.shift & 31 < $1 >> b.shift & 31 }
            let half = used[b.range].reduce(0) { $0 + bins[$1].n } / 2
            var cut = b.range.lowerBound, sum = 0
            while cut < b.range.upperBound - 1 {
                sum += bins[used[cut]].n
                cut += 1
                if sum >= half { break }
            }
            boxes[i] = box(b.range.lowerBound..<cut)
            boxes.append(box(cut..<b.range.upperBound))
        }
        var palette = [UInt8](repeating: 0, count: 768)
        for (i, b) in boxes.enumerated() {
            var t = Bin()
            for id in used[b.range] {
                let c = bins[id]
                t.n += c.n; t.r += c.r; t.g += c.g; t.b += c.b
                lookup[id] = UInt8(i)
            }
            for (c, v) in [t.r, t.g, t.b].enumerated() { palette[i * 3 + c] = UInt8(v / max(t.n, 1)) }
        }
        return palette
    }
}

/// GIF's LZW with 8-bit symbols.
private struct LZW {
    /// (prefix code, next symbol) -> code. Entries from before the last clear have an old stamp.
    private var table = [UInt32](repeating: 0, count: 4096 * 256)
    private var stamp: UInt32 = 0

    mutating func encode(_ data: UnsafeBufferPointer<UInt8>, into out: inout [UInt8]) {
        var block: [UInt8] = []
        block.reserveCapacity(255)
        var bits: UInt32 = 0, bitCount = 0, width = 9, next = 258
        func put(_ code: Int) {
            bits |= UInt32(code) << UInt32(bitCount)
            bitCount += width
            while bitCount >= 8 { byte(UInt8(bits & 255)); bits >>= 8; bitCount -= 8 }
        }
        func byte(_ b: UInt8) {
            block.append(b)
            if block.count == 255 { out.append(255); out += block; block.removeAll(keepingCapacity: true) }
        }
        newTable()
        out.append(8)
        put(256)
        var prefix = Int(data[0])
        for s in data.dropFirst() {
            let slot = prefix << 8 | Int(s), entry = table[slot]
            if entry >> 12 == stamp { prefix = Int(entry & 4095); continue }
            put(prefix)
            if next < 4096 {
                table[slot] = stamp << 12 | UInt32(next)
                if next == 1 << width { width += 1 }
                next += 1
            } else {
                put(256)
                newTable()
                width = 9
                next = 258
            }
            prefix = Int(s)
        }
        put(prefix)
        // The decoder adds an entry for that last code too, and may widen before the end code.
        if next == 1 << width, width < 12 { width += 1 }
        put(257)
        if bitCount > 0 { byte(UInt8(bits & 255)) }
        if !block.isEmpty { out.append(UInt8(block.count)); out += block }
        out.append(0)
    }

    private mutating func newTable() {
        stamp += 1
        if stamp == 1 << 20 {
            for i in table.indices { table[i] = 0 }
            stamp = 1
        }
    }
}
