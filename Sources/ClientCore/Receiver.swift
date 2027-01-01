import Foundation
import InputCore
import MediaCore
import SharedProtocol
import TransportCore

/// A successful send need not mean the path delivers datagrams. Use the
/// existing pipeline reports, with two or more poor samples during movement.
struct PointerDelivery {
    private var poorSince: UInt64?
    mutating func degraded(offered: Int, applied: Int, active: Bool, at now: UInt64) -> Bool {
        guard active, offered >= 12, applied * 4 < offered else { poorSince = nil; return false }
        guard let start = poorSince else { poorSince = now; return false }
        return now - min(now, start) >= 400_000_000
    }
}

public final class Receiver: @unchecked Sendable {
    private struct State {
        var closed = false, started = false, view: Geometry?, last = Mono.ns
        var probes = [UInt64]()
        var displays: (version: UInt64, list: DisplayInventory)?
        var sharing: UInt64?
        var quality: (generation: UInt64, value: QualityStatus)?
        var ready: UInt64?
        var pipeline = false
        var path = PathEstimator(overlay: false)
        var negotiated: Capabilities = []
        var rtt: ClockSample?, hw: Bool?, spec: VideoSpec?
    }
    public let session = nonce(), mailbox = FrameMailbox()
    public let trace: Trace
    public let clipboard: ClipboardChannel
    public let audio: AudioPlayback?
    private let link: QUICLink, capabilities: Capabilities
    private let resuming: UInt64?
    private let preferredQuality: ViewingQuality?
    /// Ephemeral identity of this attended sharing interval. Never persist or trace it.
    public var sharingGeneration: UInt64? { state.snapshot.sharing }
    private let frameEvent: ((RawFrame) throws -> UInt64?)?
    private let state = Locked(State())
    private struct PointerLane {
        var enabled = false, failed = false
        var delivery = PointerDelivery()
        var barrier: UInt64 = 0
        var latest: Packet?
        var settle: DispatchWorkItem?
        mutating func reset() { settle?.cancel(); settle = nil; latest = nil; barrier = 0 }
    }
    private let pointer = Locked(PointerLane())
    public var supportsPause: Bool { state.snapshot.pipeline }
    public var pointerFPS: Int {
        let route = trace.features.path.transport?.route
        return (route == .lan || (route == nil && trace.features.path.snapshot?.link == .lan)) ? 120 : 60
    }
    private let timer: DispatchSourceTimer
    private var decoder: VideoDecoder?
    private var continuity = Continuity()
    public var onQuality: ((QualityStatus) -> Void)?
    public var quality: QualityStatus? { state.snapshot.quality?.value }
    @discardableResult public func selectQuality(_ preset: ViewingQuality) -> Bool {
        let s = state.snapshot
        guard let active = s.quality, active.generation == s.view?.generation,
            active.value.preset != preset else { return false }
        return send(.selectQuality, id: active.generation, body: Data([preset.rawValue]))
    }
    public var onDisplays: ((DisplayInventory) -> Void)?
    public var onSwitched: ((DisplaySwitched) -> Void)?
    @discardableResult public func selectDisplay(_ id: UInt32) -> Bool {
        let snapshot = state.snapshot
        guard snapshot.negotiated.contains(.multiDisplay), let inventory = snapshot.displays,
            inventory.list.permits(id), let selection = try? SelectDisplay(id: id) else { return false }
        return send(.selectDisplay, id: inventory.version, body: selection.wire)
    }
    public var onView: ((Geometry) -> Void)?
    public var onControl: ((Packet) throws -> Void)?
    public var onFrame: ((RawFrame) -> Void)?
    public var onStop: ((Fault) -> Void)?
    public var onClock: ((ClockSample, UInt64) -> Void)?
    public var clock: ClockSample? { state.snapshot.rtt }
    public var isDirect: Bool { link.isDirect }
    public func notifyNetworkChange() { link.notifyNetworkChange() }
    public var hardware: Bool? { state.snapshot.hw }
    public var negotiated: Capabilities { state.snapshot.negotiated }
    public var videoSpec: VideoSpec? { state.snapshot.spec }
    public var active: Bool {
        let s = state.snapshot
        return s.view != nil && !s.closed
    }
    public init(
        host: String = "", port: UInt16 = QUICLink.port, identity: DeviceIdentity? = nil,
        peer: Fingerprint, trace: Trace, direct: (any DirectTransport)? = nil,
        offersInput: Bool = false, viaOverlay: Bool = false, features: Capabilities = .extensionsV2,
        deviceAudio: Bool = true, preferredQuality: ViewingQuality? = .sharpText,
        resuming: UInt64? = nil, revisions: [WireRevision] = WireRevision.allCases,
        frameEvent: ((RawFrame) throws -> UInt64?)? = nil
    ) throws {
        self.resuming = resuming
        self.preferredQuality = preferredQuality
        clipboard = ClipboardChannel(trace: trace)
        self.frameEvent = frameEvent
        let base: Capabilities = offersInput ? .phone : .viewer
        audio = features.contains(.audioOpusV1) ? try? AudioPlayback(trace: trace, useDevice: deviceAudio) : nil
        var offers = base.union(trace.metrics == nil ? [] : .metrics).union(features.intersection(.extensionsV2))
        if audio == nil { offers.remove(.audioOpusV1) }
        if !VideoDecoder.supportsHEVC { offers.remove(.hevc) }
        if let direct {
            guard offers.contains([.feedbackStreamV1, .sessionStateV1]) else { throw Fault.unsupported }
            link = try QUICLink.client(direct: direct, peer: peer)
        } else {
            guard let identity else { throw Fault.unauthorized }
            link = try QUICLink.client(host: host, port: port, identity: identity, peer: peer, revisions: revisions)
        }
        let overlay =
            link.isDirect ? link.activePath?.route != .lan : viaOverlay || link.overlay || LAN.overlayDestination(host)
        if overlay { audio?.constrainDelay() }
        if !link.isDirect && overlay && offers.contains(.pathStatsV1) { offers.insert(.viaOverlay) }
        if !link.isDirect && !overlay && (!offersInput || host == LAN.loopbackOnly.address) {
            offers.remove(.feedbackStreamV1)
        }
        self.capabilities = offers
        self.trace = trace
        var path = PathEstimator(overlay: overlay, loopback: !link.isDirect && host == LAN.loopbackOnly.address)
        if let sample = link.activePath {
            trace.features.path.observe(sample)
            path.apply(sample, at: Mono.ns)
        }
        state.withLock { $0.path = path }
        trace.features.path.update(path.statistics())
        // Allocate only after all throwing setup so an error cannot release an inactive timer.
        timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "nearview.probe", qos: .userInitiated))
        timer.schedule(deadline: .now() + 0.25, repeating: .milliseconds(overlay || link.isDirect ? 250 : 500))
        timer.setEventHandler { [weak self] in self?.probe() }
        timer.resume()
    }
    public func start() {
        guard
            state.withLock({ s in
                if s.closed || s.started { return false }
                s.started = true
                s.last = Mono.ns
                return true
            })
        else { return }
        link.onReady = { [weak self] in
            guard let self else { return }
            self.send(.hello, id: 1, body: self.link.revision.offer(self.capabilities).wire)
        }
        link.onPacket = { [weak self] packet in try self?.receive(packet) }
        link.onClose = { [weak self] why in self?.stop(why) }
        link.start()
    }
    private func offerQuality() {
        if negotiated.allowsQualityOffer {
            let offer = PipelineSample.offer | (link.supportsPointer ? 1 : 0)
            send(.featureStats, id: offer, body: trace.features.local().wire)
        }
        guard let preferredQuality, negotiated.allowsQualityOffer else { return }
        send(.featureStats, id: preferredQuality.offerID, body: trace.features.local().wire)
    }
    private func probe() {
        let now = Mono.ns
        let s = state.snapshot
        guard s.started, !s.closed else { return }
        if now > s.last && now - s.last > 6_000_000_000 {
            stop(.timeout)
            return
        }
        guard s.view != nil, link.feedbackReady else { return }
        state.withLock {
            if $0.probes.count >= 16 { $0.probes.removeFirst() }
            $0.probes.append(now)
        }
        if s.negotiated.contains(.metrics), let metrics = trace.metrics {
            send(.metricsProbe, id: now, body: words(now) + metrics.localViewer.wire)
        } else {
            send(.probe, id: now, body: words(now))
        }
        if s.negotiated.exchangesAudioStatus, let audio {
            audio.refreshStatus()
            if let report = trace.features.audio.local { send(.audioStats, id: now, body: report.wire) }
        }
        if s.negotiated.exchangesStatistics { send(.featureStats, id: now, body: trace.features.local().wire) }
    }
    private func receive(_ p: Packet) throws {
        let now = Mono.ns
        guard p.session == session, !state.snapshot.closed else { throw Fault.stale }
        state.withLock { $0.last = now }
        if p.kind == .sharing {
            guard link.revision == .current, capabilities.contains(.sessionStateV1) else { throw Fault.unsupported }
            var r = Reader(p.body)
            let generation = try r.read(UInt64.self)
            guard generation != 0 else { throw Fault.malformed }
            // A manual Mac Stop followed by a new Start cannot revive an old intent.
            guard resuming == nil || resuming == generation else { throw Fault.hostStopped }
            try state.withLock { s in
                guard s.view == nil, s.sharing == nil, !s.closed else { throw Fault.state }
                s.sharing = generation
            }
            guard link.send(p) else { throw Fault.transport }
            return
        }
        if p.kind == .view || p.kind == .accepted {
            let (view, selected) = try link.revision.parse(p, offered: capabilities)
            if link.isDirect && (sharingGeneration == nil || !selected.contains([.feedbackStreamV1, .sessionStateV1])) {
                throw Fault.unauthorized
            }
            if resuming != nil && sharingGeneration != resuming { throw Fault.hostStopped }
            if sharingGeneration != nil && !selected.contains(.sessionStateV1) { throw Fault.unsupported }
            try state.withLock { s in
                guard s.view == nil, !s.closed else { throw Fault.state }
                s.view = view
                s.negotiated = selected
            }
            trace.metrics?.begin(at: now)
            if selected.contains(.audioOpusV1) { trace.features.audio.connected(false) }
            if selected.contains(.clipboardTextV1) { try link.enableClipboard() }
            clipboard.bind(session: session, negotiated: selected) { [weak link] in link?.send($0) ?? false }
            // A feedback reply can arrive on a separate reader immediately.
            // Bind the initial geometry before initiating the extension offer.
            onView?(view)
            if selected.contains(.feedbackStreamV1) {
                try link.enableFeedback(
                    session: session, receive: { [weak self] in try self?.receive($0) },
                    ready: { [weak self] in
                        guard let self, self.active else { return }
                        self.offerQuality()
                        if selected.contains(.audioOpusV1) { self.audio?.start(self.link, session: self.session) }
                    })
            } else {
                offerQuality()
                if selected.contains(.audioOpusV1) { audio?.start(link, session: session) }
            }
            return
        }
        guard let view = state.snapshot.view else { throw Fault.unauthorized }
        switch p.kind {
        case .qualityStatus:
            guard preferredQuality != nil, negotiated.allowsQualityOffer else { throw Fault.unsupported }
            let value = try QualityStatus(wire: p.body)
            if view.generation == p.id {
                guard view.width == value.coded.width, view.height == value.coded.height else { throw Fault.format }
            }
            state.withLock { $0.quality = (p.id, value) }
            trace.features.quality.withLock { $0 = value }
            onQuality?(value)
        case .displayInventory:
            guard negotiated.contains(.multiDisplay) else { throw Fault.unsupported }
            let list = try DisplayInventory(wire: p.body)
            state.withLock { $0.displays = (p.id, list) }
            onDisplays?(list)
        case .displaySwitched:
            guard negotiated.contains(.multiDisplay) else { throw Fault.unsupported }
            // Media and control may arrive in either order. Only geometry on
            // the primary lane can invalidate the decoder and control grant.
            onSwitched?(try DisplaySwitched(wire: p.body))
        case .geometry:
            let next = try Geometry(wire: p.body)
            guard next.generation != view.generation, p.id == next.generation else { throw Fault.stale }
            if let active = state.snapshot.quality {
                guard active.generation == next.generation, next.width == active.value.coded.width,
                    next.height == active.value.coded.height else { throw Fault.format }
            } else if next.width > 1920 || next.height > 1080 { throw Fault.unsupported }
            decoder = nil
            mailbox.reset()
            state.withLock {
                $0.view = next
                $0.ready = nil
                $0.spec = nil
                $0.hw = nil
            }
            trace.metrics?.setDecoder(nil)
            onView?(next)
        case .config:
            let config = try VideoConfig(wire: p.body)
            let coded = try PixelSize(config.spec.width, config.spec.height)
            let native = coded.width == view.width && coded.height == view.height
            guard negotiated.supports(config.spec), native || (supportsPause && quality?.motionSize == coded)
            else { throw Fault.format }
            if let active = state.snapshot.quality {
                guard active.generation == view.generation, config.spec.mbps == active.value.ceilingMbps
                else { throw Fault.format }
            }
            // CoreSimulator may expose only a software VideoToolbox decoder.
            // Prefer hardware there and report the actual readback.
            #if targetEnvironment(simulator)
            decoder = try VideoDecoder(config, hardwareRequired: false)
            #else
            decoder = try VideoDecoder(config)
            #endif
            state.withLock {
                $0.hw = nil
                $0.spec = config.spec
            }
            trace.metrics?.setDecoder(nil)
            trace.metrics?.configure(config.spec)
            continuity.invalidate()
        case .picture, .timedPicture:
            guard let decoder, (p.kind == .timedPicture) == negotiated.contains(.metrics) else { throw Fault.format }
            trace.mark(.f7, p.id, at: now)
            let (seq, unit, stamp) = try AccessUnit.unpackVideo(p, hevc: decoder.config.spec.preset.hevc)
            trace.features.countVideo(bytes: unit.bytes.count, at: now)
            if let stamp, let clock {
                trace.metrics?.source(frame: p.id, hostNS: stamp, clock: clock, received: now)
            }
            let next = continuity.receive(sequence: seq, sync: unit.sync, now: now)
            if next != .decode {
                decoder.invalidateReferences()
                trace.mark(.dropped, p.id)
                trace.metrics?.drop(.viewer)
                if next == .requestIDR { requestRefresh(now) }
            } else {
                trace.mark(.f8, p.id)
                do {
                    let started = Mono.ns
                    var output = try decoder.decode(unit)
                    trace.features.pipeline.frame(since: started)
                    guard active else { return }
                    let completed = Mono.ns
                    if let frameEvent {
                        output = try RawFrame(
                            id: output.id, pixel: output.pixel, displayNS: completed,
                            eventID: frameEvent(output))
                    }
                    trace.mark(.f9, p.id, event: output.eventID, at: completed)
                    trace.mark(.decoded, p.id)
                    if state.snapshot.hw == nil {
                        let hardware = decoder.hardware
                        state.withLock { $0.hw = hardware }
                        trace.metrics?.setDecoder(hardware)
                    }
                    if mailbox.submit(output) { trace.dropForFreshness(.viewer) }
                    onFrame?(output)
                    // An ordinary ACK also retires failed decode attempts. Only
                    // a decoded picture at the new mapping may reopen input.
                    let ready = state.withLock { s -> Bool in
                        guard s.quality?.generation == view.generation, s.ready != view.generation else { return false }
                        s.ready = view.generation
                        return true
                    }
                    if ready { send(.pictureReady, id: view.generation) }
                } catch {
                    decoder.invalidateReferences()
                    trace.mark(.failure, p.id, count: 4)
                    trace.metrics?.drop(.viewer)
                    if continuity.request(now: now) == .requestIDR { requestRefresh(now) }
                }
            }
            let thermal = UInt8(clamping: ProcessInfo.processInfo.thermalState.rawValue)
            send(.ack, id: p.id, body: Data([min(3, thermal)]))
        case .echo, .metricsEcho:
            guard (p.kind == .metricsEcho) == negotiated.contains(.metrics) else { throw Fault.unsupported }
            var r = Reader(p.body)
            let t1 = try r.read(UInt64.self)
            let t2 = try r.read(UInt64.self)
            let t3 = try r.read(UInt64.self)
            let host = p.kind == .metricsEcho ? try HostCounters(reading: &r) : nil
            guard p.id == t1, state.snapshot.probes.contains(t1) else { return }
            let sample = try ClockSample(t1, t2, t3, now)
            guard
                state.withLock({ s in
                    guard let index = s.probes.firstIndex(of: t1), !s.closed else { return false }
                    s.probes.removeFirst(index + 1)
                    s.rtt = sample
                    if let transport = link.activePath {
                        s.path.apply(transport, at: now)
                        trace.features.path.observe(transport)
                    } else {
                        s.path.record(sample.rttNS / 1e6, at: now)
                    }
                    trace.features.path.update(s.path.statistics())
                    return true
                })
            else { return }
            if let host { trace.metrics?.receive(host, at: t3, clock: sample, now: now) }
            trace.mark(.probe, count: Int(sample.rttNS / 1000), at: now)
            if negotiated.contains(.pathStatsV1), let report = trace.features.path.local {
                send(.pathStats, id: t1, body: report.wire)
            }
            trace.recordPath()
            onClock?(sample, now)
        case .textConsent, .textPayload:
            try clipboard.receive(p)
        case .endSharing:
            guard negotiated.contains(.sessionStateV1), sharingGeneration != nil else { throw Fault.unsupported }
            stop(.hostStopped)
        case .audioStats:
            guard negotiated.exchangesAudioStatus else { throw Fault.unsupported }
            trace.features.audio.receive(try AudioStatistics(wire: p.body, from: .host))
        case .pathStats:
            guard negotiated.contains(.pathStatsV1) else { throw Fault.unsupported }
            let report = try PathStatistics(wire: p.body, from: .host)
            trace.features.path.receive(report)
            if report.link == .wan { audio?.constrainDelay() }
        case .featureStats:
            guard negotiated.exchangesStatistics else { throw Fault.unsupported }
            let stats = try FeatureStatistics(wire: p.body)
            trace.features.receive(stats)
            if stats.audioUnavailable && negotiated.contains(.audioOpusV1) { audio?.close() }
        case .close: stop(.hostStopped)
        case .pipeline:
            guard negotiated.allowsQualityOffer else { throw Fault.unsupported }
            let sample = try PipelineSample(wire: p.body)
            let meter = trace.features.pipeline
            meter.receive(sample)
            let local = meter.local(at: now)
            pointer.withLock { lane in
                if lane.enabled && lane.delivery.degraded(offered: local.pointerHz, applied: sample.pointerHz,
                                                          active: lane.latest != nil, at: now) {
                    // Keep the pending tail. The normal fence or idle copy
                    // delivers it before the ordered stream takes over.
                    lane.failed = true
                }
                lane.enabled = sample.datagrams && link.supportsPointer && !lane.failed
                meter.lane(lane.enabled)
            }
            let first = state.withLock { s in
                defer { s.pipeline = true }
                return !s.pipeline
            }
            let trackpad = TrackpadContacts.available && negotiated.contains(.interaction)
            if negotiated.contains(.interaction), first || (trackpad && PipelineSample.trackpadPlatform(reply: p.id) != nil) {
                try onControl?(p)
            }
            let response = first && trackpad ? PipelineSample.trackpadOffer : p.id
            send(.pipeline, id: response, body: meter.local(kbps: trace.features.videoKbps() ?? 0).wire)
        case .cursor:
            guard supportsPause, negotiated.contains(.interaction) else { throw Fault.unauthorized }
            try onControl?(p)
        case .grant, .pausedGrant, .revoke, .challenge:
            guard p.kind != .pausedGrant || supportsPause else { throw Fault.unsupported }
            guard negotiated.contains(.interaction), let onControl else { throw Fault.unauthorized }
            // Video geometry can overtake a grant and its revoke on the
            // feedback lane. Never deliver a retired grant to the controller.
            if p.kind == .grant || p.kind == .pausedGrant, negotiated.contains(.multiDisplay) || quality != nil {
                var r = Reader(p.body)
                let token = try r.read(UInt64.self), generation = try r.read(UInt64.self)
                try r.end()
                guard token != 0, generation != 0 else { throw Fault.malformed }
                guard generation == view.generation else { return }
            }
            if p.kind != .challenge { pointer.withLock { $0.reset() } }
            try onControl(p)
        default: throw Fault.unauthorized
        }
    }
    /// Preserve the last cumulative move across loss. A reliable copy before
    /// a button/key edge carries the same ID, so a delivered datagram cannot
    /// be applied twice. The idle copy covers a lost final finger lift.
    private func writeInput(_ packet: Packet) -> Bool {
        pointer.withLock { lane in
            if packet.kind == .viewerInput || packet.kind == .release {
                lane.delivery = PointerDelivery()
                lane.reset()
            }
            if let move = PointerMove(packet: packet, barrier: lane.barrier) {
                trace.features.pipeline.pointer()
                if lane.enabled {
                    var outgoing = move
                    if let last = lane.latest, let prior = PointerMove(packet: last, barrier: lane.barrier),
                       prior.absolute != move.absolute {
                        // Relative totals cannot recover a lost absolute target
                        // or vice versa. Fence a change of pointing mode.
                        guard link.send(last), let next = PointerMove(packet: packet, barrier: last.id) else { return false }
                        lane.reset()
                        lane.barrier = last.id
                        outgoing = next
                    }
                    if link.sendPointer(outgoing) {
                        lane.latest = packet
                        lane.settle?.cancel()
                        let item = DispatchWorkItem { [weak self] in self?.finishPointer(id: packet.id) }
                        lane.settle = item
                        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(65), execute: item)
                        return true
                    }
                    lane.failed = true
                    lane.enabled = false
                    trace.features.pipeline.lane(false)
                }
            }
            if let last = lane.latest, !link.send(last) { return false }
            lane.reset()
            lane.barrier = packet.id
            return link.send(packet)
        }
    }
    private func finishPointer(id: UInt64) {
        let sent = pointer.withLock { lane in
            guard let packet = lane.latest, packet.id == id else { return true }
            lane.reset()
            lane.barrier = id
            return link.send(packet)
        }
        if !sent { stop(.transport) }
    }
    private func requestRefresh(_ now: UInt64) {
        send(.refresh, id: now)
        trace.mark(.refresh)
    }
    @discardableResult public func send(_ kind: Kind, id: UInt64, body: Data = Data()) -> Bool {
        let s = state.snapshot
        guard !s.closed, s.started, s.view != nil || kind == .hello, kind.fromClient else { return false }
        do {
            let packet = try Packet(kind, session: session, id: id, body: body)
            let input = [.input, .motion, .viewerInput, .release].contains(kind)
            guard input ? writeInput(packet) : link.send(packet) else {
                stop(.transport)
                return false
            }
            return true
        } catch {
            stop(.malformed)
            return false
        }
    }
    public func stop(_ why: Fault = .closed) {
        pointer.withLock { $0.reset() }
        let first = state.withLock { s in
            if s.closed { return false }
            s.closed = true
            s.view = nil
            return true
        }
        guard first else { return }
        trace.metrics?.issue(.fault(why))
        timer.cancel()
        clipboard.close()
        audio?.close()
        mailbox.close()
        if negotiated.contains(.interaction), let final = try? Packet(.release, session: session, id: nonce()) {
            link.releaseAndClose(final)
        } else {
            link.close(why)
        }
        onStop?(why)
    }
    deinit { stop() }
}
