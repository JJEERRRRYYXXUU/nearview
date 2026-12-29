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
    // All playback instances share this short lifecycle queue because iOS
    // has one process-wide audio session. A stale close cannot deactivate a
    // successor. Neither decoding nor the real-time render callback runs here.
    private static let output = DispatchQueue(label: "nearview.audio.output", qos: .userInitiated)
    private static weak var owner: AudioPlayback?
    private var engine: AVAudioEngine?
    private var observers = [NSObjectProtocol]()
    private var configuration: NSObjectProtocol?
    private var interrupted = false, pendingStart = false
    private var restartTicket: UInt64 = 0
    private var attempts = 0
    private let joined = Locked(false)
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
    public func set(muted: Bool, volume: Float) {
        buffer.set(muted: muted, volume: volume)
        if trace.features.audio.local != nil { trace.features.audio.mute(buffer.silent) }
    }
    /// Sample the actual engine off the QUIC and render queues.
    func refreshStatus() {
        guard joined.snapshot, !closed.snapshot else { return }
        Self.output.async { [weak self] in
            guard let self, !closed.snapshot else { return }
            updateReadings()
            if useDevice && !interrupted && !pendingStart && engine?.isRunning != true {
                requestStart()
            }
        }
    }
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
                guard
                    self.closed.withLock({ ended in
                        guard !ended else { return false }
                        self.joined.withLock { $0 = true }
                        self.trace.features.audio.connected(true)
                        self.trace.features.audio.mute(self.buffer.silent)
                        return true
                    })
                else { return }
                if self.useDevice { Self.output.async { [weak self] in self?.watchOutput() } }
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
        trace.features.audio.received()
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
            trace.features.audio.decoded()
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
        let node = AVAudioSourceNode(format: format) { [buffer] silence, _, frames, list in
            let channels = UnsafeMutableAudioBufferListPointer(list)
            guard channels.count == 2, channels[0].mNumberChannels == 1, channels[1].mNumberChannels == 1,
                let l = channels[0].mData, let r = channels[1].mData,
                channels[0].mDataByteSize >= frames * 4, channels[1].mDataByteSize >= frames * 4
            else { return kAudio_ParamError }
            let first = buffer.render(
                left: .init(start: l.assumingMemoryBound(to: Float.self), count: Int(frames)),
                right: .init(start: r.assumingMemoryBound(to: Float.self), count: Int(frames)))
            silence.pointee = ObjCBool(first == nil)
            return noErr
        }
        player.attach(node)
        player.connect(node, to: player.mainMixerNode, format: format)
        return player
    }
    private func updateReadings() {
        let counts = buffer.outputCounts
        let running = engine?.isRunning == true
        var route = AudioRoute.unknown
        var sampleRate = 0.0
        if useDevice {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            let session = AVAudioSession.sharedInstance()
            sampleRate = session.sampleRate
            if let port = session.currentRoute.outputs.first?.portType {
                switch port {
                case .builtInSpeaker, .builtInReceiver: route = .speaker
                case .headphones: route = .headphones
                case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: route = .bluetooth
                default: route = .external
                }
            }
            #else
            route = .system
            sampleRate = engine?.outputNode.inputFormat(forBus: 0).sampleRate ?? 0
            #endif
        }
        trace.features.audio.output(
            running: running, route: route, sampleRate: sampleRate,
            rendered: counts.rendered, audible: counts.audible)
    }

    private func watchOutput() {
        guard !closed.snapshot else { return }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        Self.owner = self
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(
            center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: session, queue: nil
            ) { [weak self] note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                    let type = AVAudioSession.InterruptionType(rawValue: raw)
                else { return }
                Self.output.async { [weak self] in self?.interruption(began: type == .began) }
            })
        observers.append(
            center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: session, queue: nil
            ) { [weak self] note in
                let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                // Category changes include our own activation, not a new device.
                guard reason != AVAudioSession.RouteChangeReason.categoryChange.rawValue else { return }
                Self.output.async { [weak self] in self?.requestStart() }
            })
        observers.append(
            center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil
            ) { [weak self] _ in
                Self.output.async { [weak self] in self?.interruption(began: false) }
            })
        #endif
        startEngine()
    }
    private func interruption(began: Bool) {
        guard !closed.snapshot else { return }
        interrupted = began
        if began {
            restartTicket &+= 1
            pendingStart = false
            stopEngine()
            buffer.reset()
            updateReadings()
        } else {
            requestStart()
        }
    }
    private func requestStart(delayMS: Int = 120) {
        guard !closed.snapshot, !interrupted else { return }
        restartTicket &+= 1
        let ticket = restartTicket
        pendingStart = true
        stopEngine()
        buffer.reset()
        updateReadings()
        Self.output.asyncAfter(deadline: .now() + .milliseconds(delayMS)) { [weak self] in
            guard let self, !closed.snapshot, restartTicket == ticket else { return }
            pendingStart = false
            startEngine()
        }
    }
    private func stopEngine() {
        if let configuration { NotificationCenter.default.removeObserver(configuration) }
        configuration = nil
        engine?.stop()
        engine = nil
    }
    private func startEngine() {
        guard !closed.snapshot, !interrupted else { return }
        do {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            guard Self.owner === self else { return }
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback || session.mode != .default {
                try session.setCategory(.playback, mode: .default)
            }
            try? session.setPreferredSampleRate(Double(OpusPacket.rate))
            try? session.setPreferredIOBufferDuration(Double(OpusPacket.durationNS) / 1e9)
            try session.setActive(true)
            #endif
            // Construct after activation. The main mixer converts the fixed
            // 48 kHz planar source to the negotiated route (including 44.1 kHz).
            let player = try makeEngine()
            guard player.outputNode.inputFormat(forBus: 0).sampleRate > 0 else { throw Fault.hardware }
            player.prepare()
            try player.start()
            guard !closed.snapshot else {
                player.stop()
                return
            }
            engine = player
            attempts = 0
            configuration = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: player, queue: nil
            ) { [weak self, weak player] _ in
                Self.output.async { [weak self, weak player] in
                    guard let self, let player, self.engine === player else { return }
                    self.requestStart()
                }
            }
            updateReadings()
        } catch {
            // A transient route with no output must not permanently kill QUIC.
            attempts = min(5, attempts + 1)
            requestStart(delayMS: 125 << attempts)
        }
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
        if joined.snapshot { trace.features.audio.connected(false) }
        let old = channel.withLock { reference -> QUICLink? in
            defer { reference = nil }
            return reference
        }
        old?.close()
        Self.output.async { [self] in
            restartTicket &+= 1
            for token in observers { NotificationCenter.default.removeObserver(token) }
            observers.removeAll()
            stopEngine()
            if joined.snapshot { updateReadings() }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if Self.owner === self {
                Self.owner = nil
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
            #endif
        }
    }
}
