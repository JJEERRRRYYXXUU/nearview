#if os(macOS)
import AudioToolbox
import CoreMedia
import Foundation
import MediaCore
import SharedProtocol

/// ScreenCaptureKit may split a 10 ms codec block across sample buffers.
struct AudioCapture {
    private var pcm = [Float]()
    private var stamp: UInt64 = 0
    private var last: UInt64 = 0
    private var failures = 0

    /// A transient bad buffer breaks continuity. Several in succession mean
    /// this output is unusable for the negotiated format. Video can continue.
    mutating func accept(_ buffer: CMSampleBuffer, trace: Trace, deliver: (StereoBlock) -> Void) -> Bool {
        // ScreenCaptureKit can supply empty discontinuity markers on
        // route changes. They carry no samples and are not a format failure.
        if buffer.isValid && buffer.numSamples == 0 {
            pcm.removeAll(keepingCapacity: true)
            return true
        }
        do {
            try consume(buffer, deliver: deliver)
            failures = 0
            return true
        } catch {
            pcm.removeAll(keepingCapacity: true)
            trace.mark(.audioDrop, count: 1)
            failures += 1
            if failures < 3 { return true }
            trace.mark(.audioUnavailable)
            return false
        }
    }
    mutating func consume(_ buffer: CMSampleBuffer, deliver: (StereoBlock) -> Void) throws {
        let received = Mono.ns
        guard buffer.isValid, buffer.dataReadiness == .ready,
            let format = buffer.formatDescription?.audioStreamBasicDescription,
            format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate == 48_000,
            format.mChannelsPerFrame == 2, format.mBitsPerChannel == 32,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
            (1...OpusPacket.rate / 5).contains(buffer.numSamples)
        else { throw Fault.format }
        let n = buffer.numSamples
        let time = Mono.ns(seconds: buffer.presentationTimeStamp.seconds)
        let start = time > 0 && time <= received && received - time <= 200_000_000 ? time : received
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard format.mBytesPerFrame == (planar ? 4 : 8) else { throw Fault.format }
        try buffer.withAudioBufferList { list, _ in
            guard list.count == (planar ? 2 : 1),
                list.allSatisfy({
                    $0.mData != nil && $0.mNumberChannels == (planar ? 1 : 2)
                        && $0.mDataByteSize >= n * Int(format.mBytesPerFrame)
                })
            else { throw Fault.bounds }
            let left = list[0].mData!.assumingMemoryBound(to: Float.self)
            let right = planar ? list[1].mData!.assumingMemoryBound(to: Float.self) : left + 1
            let stride = planar ? 1 : 2
            if !pcm.isEmpty, start > stamp, start - stamp > 50_000_000 { pcm.removeAll(keepingCapacity: true) }
            for i in 0..<n {
                if pcm.isEmpty { stamp = max(last + 1, start + UInt64(i) * 1_000_000_000 / 48_000) }
                let l = left[i * stride]
                let r = right[i * stride]
                guard l.isFinite, r.isFinite else { throw Fault.format }
                pcm.append(l)
                pcm.append(r)
                if pcm.count == OpusPacket.frames * 2 {
                    deliver(try StereoBlock(pcm, timestamp: stamp))
                    pcm.removeAll(keepingCapacity: true)
                    last = stamp
                }
            }
        }
    }
}
#endif
