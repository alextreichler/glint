import Accelerate
import AVFoundation

/// Mixes microphone and system audio into one 48 kHz stereo track as they arrive. Browsers and
/// chat apps only play a file's first audio track, so two separate tracks would lose one source.
/// Not thread-safe: the recorder uses it from its own queue.
final class AudioMixer {
    enum Source { case microphone, system }
    static let sampleRate = 48_000

    private let start: CMTime
    private var pending: [Float] = []           // interleaved stereo; pending[head] is the start of frame `base`
    private var head = 0
    private var base = 0
    private var expected: [Source: Int] = [:]   // where each source's next buffer should begin

    /// `start` is the host time of frame 0.
    init(start: CMTime) { self.start = start }

    func frameIndex(at time: CMTime) -> Int {
        Int((CMTimeGetSeconds(CMTimeSubtract(time, start)) * Double(Self.sampleRate)).rounded())
    }

    func add(_ samples: [Float], at time: CMTime, from source: Source) {
        var frame = frameIndex(at: time)
        // Timestamps jitter by a few samples; butt buffers together unless there's a real gap.
        if let e = expected[source], abs(e - frame) < Self.sampleRate / 100 { frame = e }
        let count = samples.count / 2
        expected[source] = frame + count

        let skip = max(0, base - frame)         // before the start, or already written
        guard skip < count else { return }
        let offset = head + (frame + skip - base) * 2
        let needed = offset + (count - skip) * 2
        if pending.count < needed { pending.append(contentsOf: repeatElement(0, count: needed - pending.count)) }
        pending.withUnsafeMutableBufferPointer { p in
            samples.withUnsafeBufferPointer { s in
                let to = p.baseAddress! + offset
                vDSP_vadd(to, 1, s.baseAddress! + skip * 2, 1, to, 1, vDSP_Length((count - skip) * 2))
            }
        }
    }

    /// Everything up to `time`, with silence where no source delivered audio.
    func drain(upTo time: CMTime) -> CMSampleBuffer? {
        let count = frameIndex(at: time) - base
        guard count > 0 else { return nil }
        let have = min(count * 2, pending.count - head)
        var out = [Float](repeating: 0, count: count * 2)
        if have > 0 {
            var lo: Float = -1, hi: Float = 1
            pending.withUnsafeBufferPointer { vDSP_vclip($0.baseAddress! + head, 1, &lo, &hi, &out, 1, vDSP_Length(have)) }
        }
        head += have
        if head > Self.sampleRate * 2 {         // now and then, rather than shifting everything each time
            pending.removeFirst(head)
            head = 0
        }
        let pts = CMTimeAdd(start, CMTime(value: CMTimeValue(base), timescale: CMTimeScale(Self.sampleRate)))
        base += count
        return Self.sampleBuffer(out, pts: pts)
    }

    /// Float PCM of any channel layout as interleaved stereo; mono goes to both sides.
    static func stereoSamples(_ buffer: CMSampleBuffer) -> [Float]? {
        guard let f = buffer.formatDescription?.audioStreamBasicDescription,
              f.mFormatID == kAudioFormatLinearPCM, f.mBitsPerChannel == 32,
              f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              Int(f.mSampleRate) == sampleRate else { return nil }
        let n = buffer.numSamples
        return try? buffer.withAudioBufferList { list, _ -> [Float]? in
            guard let left = list.first?.mData?.assumingMemoryBound(to: Float.self) else { return nil }
            let planar = f.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
            let step = planar ? 1 : Int(f.mChannelsPerFrame)
            var right = left
            if planar, list.count > 1, let r = list[1].mData { right = r.assumingMemoryBound(to: Float.self) }
            if !planar, step > 1 { right = left + 1 }
            var out = [Float](repeating: 0, count: n * 2)
            for i in 0..<n {
                out[i * 2] = left[i * step]
                out[i * 2 + 1] = right[i * step]
            }
            return out
        }
    }

    private static let format: CMAudioFormatDescription? = {
        var d = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var out: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &out)
        return out
    }()

    private static func sampleBuffer(_ samples: [Float], pts: CMTime) -> CMSampleBuffer? {
        guard let format else { return nil }
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        guard samples.withUnsafeBytes({
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }) == noErr else { return nil }
        var out: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count / 2,
            presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &out)
        return out
    }
}
