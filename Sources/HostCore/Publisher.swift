#if os(macOS)
import Foundation
import MediaCore
import SharedProtocol
import TransportCore

/// The host app creates one publisher only after an explicit local start action.
/// Capture begins after a mutually authenticated hello with compatible capabilities.
public final class Publisher: @unchecked Sendable {
    private struct State {
        var closed = false, session: UInt64 = 0
        var link: QUICLink?
        var pending = [UInt64: UInt64]()
        var refresh = RefreshGate()
        var active = false, acceptsInput = false, reportedLoss = false, metrics = false
        var thermal = 0
        var ackMS = 0.0
        var currentRate = 0
        var lastContact: UInt64 = 0
        var firstAuth: UInt64 = 0
    }
    private let state = Locked(State())
    private let encoder: VideoEncoder, listener: QUICHost, source: FrameSource, trace: Trace
    private var sent: VideoConfig?, sequence: UInt64 = 0
    private var adaptation: BitrateController
    public let geometry: Geometry
    private var worker: LatestWorker<RawFrame>!
    private let monitor: DispatchSourceTimer
    public var onListening: ((UInt16) -> Void)?
    public var onViewing: ((UInt64) -> Void)?
    public var onStop: ((Fault) -> Void)?
    public var onControl: ((Packet) throws -> Void)?
    public var onTick: ((UInt64) -> Void)?
    public var hardware: Bool? { encoder.hardware }
    public var spec: VideoSpec { encoder.spec }
    public var session: UInt64 { state.snapshot.session }
    public var acceptsInput: Bool { state.snapshot.acceptsInput }
    public var pending: Int { state.withLock { $0.pending.count } }
    public var measuredTransfer: QUICLink.Transfer? { state.snapshot.link?.measuredTransfer }
    public var currentRate: Int { state.snapshot.currentRate }
    public var dropped: Int { worker.replaced + trace.total(.dropped) }
    public init(
        source: FrameSource, spec: VideoSpec, lan: LAN, port: UInt16 = QUICLink.port, identity: DeviceIdentity,
        peer: Fingerprint, trace: Trace, tuning: EncoderTuning = .standard, advertise: Bool = false
    ) throws {
        self.source = source
        self.trace = trace
        geometry = try Geometry(nonce(), width: spec.width, height: spec.height)
        var options = tuning
        options.limitNetworkBursts = !lan.loopback
        encoder = try VideoEncoder(spec, tuning: options)
        trace.metrics?.configure(spec)
        adaptation = BitrateController(ceiling: spec.mbps)
        listener = try QUICHost(lan: lan, port: port, identity: identity, peer: peer, advertise: advertise)
        // An inactive dispatch source cannot be released if initialization throws.
        monitor = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "nearview.watchdog", qos: .userInteractive))
        state.withLock {
            $0.currentRate = spec.mbps
            $0.refresh.request()
        }
        trace.mark(.bitrate, count: spec.mbps)
        worker = LatestWorker(label: "nearview.encode") { [weak self] frame in self?.encode(frame) }
        monitor.schedule(deadline: .now() + 0.05, repeating: .milliseconds(50))
        monitor.setEventHandler { [weak self] in self?.tick() }
        monitor.resume()
    }
    public func start() {
        guard
            state.withLock({ s in
                if s.active || s.closed { return false }
                s.active = true
                return true
            })
        else { return }
        listener.onReady = { [weak self] p in self?.onListening?(p) }
        listener.onFailure = { [weak self] reason in self?.stop(reason) }
        listener.onAccept = { [weak self] link in
            guard let self else {
                link.close()
                return
            }
            let admitted = self.state.withLock { s in
                guard s.active, !s.closed, s.link == nil else { return false }
                s.link = link
                s.firstAuth = Mono.ns
                return true
            }
            guard admitted else {
                link.close()
                return
            }
            link.onPacket = { [weak self] packet in try self?.receive(packet) }
            link.onClose = { [weak self] why in self?.stop(why) }
            link.start()
        }
        listener.start()
    }
    private func tick() {
        let s = state.snapshot
        let now = Mono.ns
        guard !s.closed, s.active else { return }
        if s.link != nil {
            let last = max(s.firstAuth, s.lastContact)
            if now >= last && now - last > 4_000_000_000 {
                stop(.timeout)
                return
            }
            if let oldest = s.pending.values.min(), now >= oldest, now - oldest > 2_000_000_000 {
                stop(.timeout)
                return
            }
        }
        onTick?(now)
    }
    private func receive(_ p: Packet) throws {
        let now = Mono.ns
        guard !state.snapshot.closed else { throw Fault.closed }
        if p.kind == .hello {
            let capability = try Capabilities(wire: p.body)
            guard capability.supports(spec), !capability.contains(.metrics) || trace.metrics != nil else {
                throw Fault.unsupported
            }
            try state.withLock { s in
                guard !s.closed, s.session == 0 else { throw Fault.state }
                s.session = p.session
                s.lastContact = now
                s.acceptsInput = capability.contains(.interaction)
                s.metrics = capability.contains(.metrics)
            }
            trace.metrics?.begin(at: now)
            try send(.view, id: 1, body: geometry.wire)
            onViewing?(p.session)
            Task { [weak self] in
                guard let self, !self.state.snapshot.closed else { return }
                do {
                    try await self.source.start(
                        deliver: { [weak self] frame in self?.accept(frame) },
                        failure: { [weak self] _ in self?.stop(.hardware) })
                    if self.state.snapshot.closed { await self.source.stop() }
                } catch { self.stop(.hardware) }
            }
            return
        }
        try state.withLock { s in
            guard !s.closed, s.session == p.session else { throw Fault.stale }
            s.lastContact = now
        }
        switch p.kind {
        case .ack:
            try state.withLock { s in
                guard let thermal = p.body.first, thermal <= 3, let sent = s.pending.removeValue(forKey: p.id),
                    now >= sent
                else { throw Fault.malformed }
                s.thermal = Int(thermal)
                s.ackMS = Double(now - sent) / 1e6
            }
        case .probe, .metricsProbe:
            guard (p.kind == .metricsProbe) == state.snapshot.metrics else { throw Fault.unsupported }
            var r = Reader(p.body)
            let t1 = try r.read(UInt64.self)
            if p.kind == .metricsProbe, let metrics = trace.metrics {
                let viewer = try ViewerCounters(reading: &r)
                metrics.receive(viewer)
                let counters = metrics.localHost.wire
                try send(.metricsEcho, id: p.id, body: words(t1, now, Mono.ns) + counters)
            } else {
                try send(.echo, id: p.id, body: words(t1, now, Mono.ns))
                if let rtt = state.snapshot.link?.qualitySample.rtt { trace.metrics?.transportRTT(milliseconds: rtt) }
            }
        case .refresh:
            state.withLock {
                $0.refresh.request()
                $0.reportedLoss = true
            }
        case .close: stop()
        case .heartbeat, .release, .input, .motion:
            if let onControl { try onControl(p) } else if p.kind != .release { throw Fault.unauthorized }
        default: throw Fault.unauthorized
        }
    }
    private func accept(_ frame: RawFrame) {
        guard !state.snapshot.closed else { return }
        if worker.put(frame) { trace.metrics?.drop(.host) }
    }
    private func encode(_ frame: RawFrame) {
        let now = Mono.ns
        let snapshot = state.snapshot
        guard !snapshot.closed else { return }
        let path = snapshot.link?.qualitySample ?? (rtt: 0, loss: 0)
        let oldest = snapshot.pending.values.min() ?? now
        let waiting = Double(now - min(oldest, now)) / 1e6
        let age = max(
            Double(now - min(now, frame.displayNS)) / 1e6, max(0, waiting - (path.rtt > 0 ? path.rtt : snapshot.ackMS)))
        let signals = Feedback(
            rttMS: path.rtt > 0 ? path.rtt : snapshot.ackMS, ageMS: age,
            loss: max(path.loss, snapshot.reportedLoss ? 0.02 : 0),
            thermal: max(snapshot.thermal, ProcessInfo.processInfo.thermalState.rawValue))
        let rate = adaptation.observe(signals, at: now)
        if rate != snapshot.currentRate {
            do { try encoder.setBitrate(rate) } catch {
                stop(.hardware)
                return
            }
            trace.mark(.bitrate, count: rate)
            state.withLock { $0.currentRate = rate }
        }
        trace.mark(.queue, frame.id, count: snapshot.pending.count)
        let admission = state.withLock { s -> Bool? in
            guard !s.closed, s.session != 0, s.pending.count < 3 else { return nil }
            let force = s.refresh.consume(at: now)
            if force { s.reportedLoss = false }
            return force
        }
        guard let force = admission else {
            trace.mark(.dropped, frame.id)
            trace.metrics?.drop(.host)
            return
        }
        do {
            trace.mark(.f3, frame.id)
            let unit = try encoder.encode(frame, forceIDR: force)
            trace.mark(.f4, frame.id, count: unit.bytes.count)
            trace.mark(.encoded, frame.id)
            if let metrics = trace.metrics, metrics.localHost.hardware == nil { metrics.setEncoder(encoder.hardware) }
            guard let config = encoder.config, !force || unit.sync else { throw Fault.format }
            if config != sent {
                guard unit.sync else { throw Fault.format }
                try send(.config, id: unit.id, body: config.wire)
                sent = config
            }
            sequence += 1
            try state.withLock { s in
                guard !s.closed else { throw Fault.closed }
                s.pending[unit.id] = Mono.ns
            }
            trace.mark(.f5, unit.id)
            let media = unit.payload(sequence: sequence, sourceNS: snapshot.metrics ? frame.displayNS : nil)
            try send(snapshot.metrics ? .timedPicture : .picture, id: unit.id, body: media) { [trace] in
                trace.mark(.f6, unit.id)
            }
        } catch { stop(error as? Fault ?? .hardware) }
    }
    public func send(_ kind: Kind, id: UInt64, body: Data = Data(), completion: (() -> Void)? = nil) throws {
        let s = state.snapshot
        guard !s.closed, let link = s.link, s.session != 0 else { throw Fault.closed }
        let p = try Packet(kind, session: s.session, id: id, body: body)
        guard link.send(p, completion: completion) else { throw Fault.transport }
    }
    public func stop(_ why: Fault = .closed) {
        let first = state.withLock { s in
            if s.closed { return false }
            s.closed = true
            s.active = false
            s.pending.removeAll()
            return true
        }
        guard first else { return }
        trace.metrics?.issue(.fault(why))
        monitor.cancel()
        worker.close()
        listener.stop()
        onStop?(why)
        Task { [source] in await source.stop() }
    }
    public func finalEncoderReadback() throws -> EncoderReadback {
        guard state.snapshot.closed else { throw Fault.state }
        worker.drained()
        return encoder.readback
    }
    public func waitForEncoder() { worker.drained() }
    deinit { stop() }
}
#endif
