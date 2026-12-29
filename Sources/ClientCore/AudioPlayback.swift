import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import MediaCore
import SharedProtocol
import TransportCore

/// The decoder belongs to the audio transport queue. AVAudioEngine lifecycle
/// runs on a separate serial queue. Mute/cutoff silence the ring immediately.
public final class AudioPlayback: @unchecked Sendable {
    public let buffer = AudioJitterBuffer()
    private let codec: OpusCodec
    private let trace: Trace
    private let useDevice: Bool
    private let closed = Locked(false)
    private let output = DispatchQueue(label: "nearview.audio.output", qos: .userInitiated)
    private var engine: AVAudioEngine?
    private var last: UInt64 = 0, lastTime: UInt64 = 0
    private var minimumTransit: Double?
    private let maximumLatenessMS = Locked(80)
    public func constrainDelay() {
        maximumLatenessMS.withLock { $0 = 55 }
        buffer.constrainForWAN()
    }
    private var lastArrival: UInt64 = 0, stableLate = 0
    private let channel = Locked<QUICLink?>(nil)
    public var onDecoded: ((OpusPacket, StereoBlock) -> Void)?
    public var available: Bool { !closed.snapshot }
    public init(trace: Trace, useDevice: Bool = true) throws {
        codec = try OpusCodec(.decode)
        self.trace = trace
        self.useDevice = useDevice
    }
    public func set(muted: Bool, volume: Float) { buffer.set(muted: muted, volume: volume) }
    func start(_ primary: QUICLink, session: UInt64) {
        do {
            let stream = try primary.openAudio()
            channel.withLock { $0 = stream }
            guard !closed.snapshot else {
                stream.close()
                return
            }
            let join = try Packet(.audioJoin, session: session, id: 1)
            stream.onReady = { [weak self, weak stream] in
                guard let self, let stream, !self.closed.snapshot, stream.send(join) else {
                    stream?.close()
                    return
                }
                if self.useDevice { self.output.async { [weak self] in self?.startEngine() } }
            }
            stream.onPacket = { [weak self] packet in
                guard let self, packet.session == session else { throw Fault.unauthorized }
                try self.receive(OpusPacket(packet))
            }
            stream.onClose = { [weak self] _ in self?.unavailable() }
            stream.start()
        } catch { unavailable() }
    }
    func receive(_ packet: OpusPacket, now: UInt64 = Mono.ns) throws {
        guard !closed.snapshot, packet.sequence > last, packet.sequence < UInt64(Int64.max),
            packet.timestamp > lastTime
        else { throw Fault.stale }
        trace.mark(.audioReceive, packet.sequence, at: now)
        if packet.sequence != last + 1 {
            trace.mark(.audioDrop, count: Int(min(65535, packet.sequence - last - 1)))
            codec.reset()
        }
        let gap = now - min(now, lastArrival)
        let sourceGap = packet.timestamp - lastTime
        // Silence can leave an unprimed block in the ring. Do not replay that
        // fragment when ScreenCaptureKit starts sending samples again.
        if lastTime != 0 && sourceGap > 80_000_000 { buffer.reset() }
        last = packet.sequence
        lastTime = packet.timestamp
        lastArrival = now
        // Absolute epochs differ. Limit *excess* delay relative to the best observed
        // path and slowly age out clock skew. Late reliable bursts cannot accumulate.
        let transit = Double(now) - Double(packet.timestamp)
        let baseline = min(transit, (minimumTransit ?? transit) + 20_000)
        minimumTransit = baseline
        if transit - baseline > Double(maximumLatenessMS.snapshot) * 1e6 {
            // Ignore a burst of delayed reliable packets. A sustained, paced
            // stream at a new path delay should recover without seconds of silence.
            let paced = (5_000_000...18_000_000).contains(gap) && (5_000_000...18_000_000).contains(sourceGap)
            stableLate = paced ? stableLate + 1 : 0
            guard stableLate >= 6 else {
                trace.mark(.audioDrop, count: 1)
                codec.reset()
                return
            }
            minimumTransit = transit
            buffer.reset()
        }
        stableLate = 0
        do {
            let block = try codec.decode(packet)
            guard !closed.snapshot else { return }
            trace.mark(.audioDecode, packet.sequence)
            let drops = buffer.push(block)
            if drops > 0 { trace.mark(.audioDrop, count: drops) }
            trace.mark(.audioDepth, count: buffer.depthMS)
            onDecoded?(packet, block)
        } catch {
            codec.reset()
            trace.mark(.audioDrop, count: 1)
        }
    }

    /// The same source and mixer can render offline in a test with no device output.
    func makeEngine() throws -> AVAudioEngine {
        guard !closed.snapshot, let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw Fault.hardware
        }
        let player = AVAudioEngine()
        let node = AVAudioSourceNode(format: format) { [buffer] _, _, frames, list in
            let channels = UnsafeMutableAudioBufferListPointer(list)
            guard channels.count == 2, let l = channels[0].mData, let r = channels[1].mData,
                channels[0].mDataByteSize >= frames * 4, channels[1].mDataByteSize >= frames * 4
            else { return kAudio_ParamError }
            buffer.render(
                left: .init(start: l.assumingMemoryBound(to: Float.self), count: Int(frames)),
                right: .init(start: r.assumingMemoryBound(to: Float.self), count: Int(frames)))
            return noErr
        }
        player.attach(node)
        player.connect(node, to: player.mainMixerNode, format: format)
        return player
    }
    private func startEngine() {
        do {
            let player = try makeEngine()
            #if os(iOS) && !targetEnvironment(macCatalyst)
            // Output only. Respect Silent Mode and coexist with other audio.
            // Hardware route preferences are requests, never codec assumptions.
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.ambient, mode: .default)
            try? session.setPreferredSampleRate(Double(OpusPacket.rate))
            try? session.setPreferredIOBufferDuration(Double(OpusPacket.durationNS) / 1e9)
            #endif
            guard !closed.snapshot else { return }
            try player.start()
            if closed.snapshot { player.stop() } else { engine = player }
        } catch { unavailable() }
    }
    private func unavailable() {
        guard !closed.snapshot else { return }
        trace.mark(.audioUnavailable)
        close()
    }
    func close() {
        guard
            closed.withLock({ previous in
                defer { previous = true }
                return !previous
            })
        else { return }
        buffer.close()
        let old = channel.withLock { reference -> QUICLink? in
            defer { reference = nil }
            return reference
        }
        old?.close()
        output.async { [self] in
            engine?.stop()
            engine = nil
        }
    }
}
