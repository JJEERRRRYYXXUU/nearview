#if os(macOS)
import CoreVideo
import Foundation
import InputCore
import MediaCore
import SharedProtocol
import TransportCore

/// The host app creates one publisher only after an explicit local start action.
/// Capture begins after a mutually authenticated hello with compatible capabilities.
public final class Publisher: @unchecked Sendable {
    private struct Job {
        enum Reason { case capture, refine, recovery }
        let frame: RawFrame
        let reason: Reason
    }
    private struct Flight {
        let started: UInt64, pacingNS: UInt64
        let sync: Bool
        let bytes: Int
        var written: UInt64?
        var expected: UInt64 { written ?? (started &+ pacingNS) }
    }
    private struct State {
        var policy: PathController
        var pacer = VideoPacer()
        var sending: UInt64?
        var needsSync = false, pipeline = false
        var motion = MotionBudget()
        var scaled = false, restored = false
        var captureFPS = 0
        var publishedSpec: VideoSpec?
        var lastRTT: UInt64 = 0
        var deferredAt: UInt64?
        var retries = 0
        var cadence = VideoCadence()
        var latest: RawFrame?
        var encodedID: UInt64 = 0
        var retry: Job.Reason?
        var closed = false, session: UInt64 = 0
        var link: QUICLink?
        var pending = [UInt64: Flight]()
        // Overlap only a small, fully written motion frame with the native
        // return. Check actual bytes again before admission. Never let two
        // syncs or a repair share a window.
        var roomForReturn: Bool {
            guard scaled, !reportedLoss, sending == nil, policy.sendLimit == 2,
                let budget = policy.budget, pending.count == 1, let last = pending.values.first,
                last.written != nil, !last.sync else { return false }
            return last.bytes <= budget.flightBytes / 3
        }
        var refresh = RefreshGate()
        var active = false, acceptsInput = false, reportedLoss = false, metrics = false
        var negotiated: Capabilities = []
        var thermal = 0
        var ackMS = 0.0
        var lastContact: UInt64 = 0, lastProbe: UInt64 = 0
        var firstAuth: UInt64 = 0
        var challenge: (UInt64, Capabilities)?
        var captureStart: Task<Void, Never>?
        var inventory: (version: UInt64, list: DisplayInventory)?
        var switching = false
        var awaitingPicture: UInt64?
        var latestDisplay: UInt32?
        var requestedDisplay: UInt32?
        var wanted: ViewingQuality?
        var quality: QualityStatus?
        var displayRequests: AsyncStream<Void>.Continuation?
    }
    private let state: Locked<State>
    private let supported: Capabilities
    let sharingGeneration: UInt64?
    let approval: InteractiveApproval?
    var approvalScope: (generation: UInt64, peer: String)? {
        let s = state.snapshot
        guard !s.closed, s.session != 0, s.acceptsInput, let generation = sharingGeneration,
            s.negotiated.contains(.sessionStateV1), let peer = s.link?.pinnedPeer else { return nil }
        return (generation, peer.display)
    }
    var keepsInteractive: Bool {
        guard let scope = approvalScope else { return false }
        return approval?.permits(scope.generation, peer: scope.peer) == true
    }
    var supportsPause: Bool { state.snapshot.pipeline }
    var onPointer: (@Sendable (PointerMove) -> Void)?
    private func sendPipeline(id: UInt64) throws {
        let sample = trace.features.pipeline.local(kbps: trace.features.videoKbps() ?? 0)
        try send(.pipeline, id: id, body: sample.wire)
    }
    var lastProbe: UInt64 { state.snapshot.lastProbe }
    var onDisplayReady: (() -> Void)?
    var onDrained: (() -> Void)?
    private let profile: QualityProfile
    public let clipboard: ClipboardChannel
    private let audio: AudioSender?
    public var negotiated: Capabilities { state.snapshot.negotiated }
    private let listener: QUICHost, source: FrameSource, trace: Trace
    private let encoders: Locked<VideoEncoder>
    private var encoder: VideoEncoder { encoders.snapshot }
    private let preferHEVC: Bool, loopback: Bool
    private let ownerSpec: VideoSpec
    private var requested: VideoSpec
    // Accessed only by the serial encoder worker or after it has drained.
    private var motionEncoder: MotionEncoder?
    private var warmedRate: Int?
    /// Use the first paced motion write to prepare the still chain. No
    /// picture is submitted to it until the viewer and pacer are ready.
    private func prepareStill(_ budget: WANBudget) {
        let initial = WANBudget(kbps: budget.kbps * 35 / 100)
        guard warmedRate != initial.kbps else { return }
        var options = tuning
        options.wanBudget = initial
        if let fresh = try? VideoEncoder(encoder.spec, tuning: options) {
            encoders.withLock { $0 = fresh }
            appliedKbps = initial.kbps
            warmedRate = initial.kbps
        }
    }
    private enum MotionPath { case preferred, bounded, disabled }
    private var motionPath = MotionPath.preferred
    private func resetMotionEncoder() {
        warmedRate = nil
        motionEncoder = nil
        motionPath = .preferred
    }
    private let tuning: EncoderTuning
    private var appliedKbps: Int, appliedWAN: Bool
    private var sent: VideoConfig?, sequence: UInt64 = 0
    private let currentGeometry: Locked<Geometry>
    // Both the video worker and the watchdog can change detail state. Fence
    // their ordered status sends against a concurrent capture reconfiguration.
    private let statusOrder = Locked(())
    public var geometry: Geometry { currentGeometry.snapshot }
    var onDisplayChange: (() -> Void)?
    public var offersDisplaySwitching: Bool { supported.contains(.multiDisplay) }
    public var onActiveDisplay: ((String) -> Void)?
    public var waitingForPicture: Bool {
        let s = state.snapshot
        return s.switching || s.awaitingPicture != nil || (s.negotiated.contains(.multiDisplay) && s.latestDisplay == nil)
    }
    var controlDisplay: UInt32? {
        let s = state.snapshot
        guard !s.closed, !s.switching, s.awaitingPicture == nil else { return nil }
        return s.latestDisplay
    }
    private var worker: LatestWorker<Job>!
    private let monitor, restore: DispatchSourceTimer
    public var onListening: ((UInt16) -> Void)?
    public var onViewing: ((UInt64) -> Void)?
    public var onStop: ((Fault) -> Void)?
    public var onControl: ((Packet) throws -> Void)?
    public var onTick: ((UInt64) -> Void)?
    public var hardware: Bool? { encoder.hardware }
    public var spec: VideoSpec { encoder.spec }
    public var publishedSpec: VideoSpec { state.snapshot.publishedSpec ?? spec }
    public var session: UInt64 { state.snapshot.session }
    public var acceptsInput: Bool { state.snapshot.acceptsInput }
    /// One write may be in progress. Already transmitted pictures awaiting
    /// feedback consume the separate byte/RTT window, never another write.
    public var sendDepth: Int { state.withLock { $0.sending == nil ? 0 : 1 } }
    public var pending: Int { state.withLock { $0.pending.count } }
    public var measuredTransfer: QUICLink.Transfer? { state.snapshot.link?.measuredTransfer }
    public var targetKbps: Int { state.withLock { $0.policy.targetKbps } }
    public var currentRate: Int { (targetKbps + 500) / 1000 }
    public var path: PathStatistics { state.withLock { $0.policy.statistics } }
    public var dropped: Int { worker.replaced + trace.total(.dropped) }
    public init(
        source: FrameSource, spec: VideoSpec, lan: LAN?, port: UInt16 = QUICLink.port, identity: DeviceIdentity?,
        peer: Fingerprint, trace: Trace, tuning: EncoderTuning = .standard, advertise: Bool = false,
        audioEnabled: Bool = true, profile: QualityProfile = .balanced, features: Capabilities = .extensionsV2,
        preferHEVC: Bool = false, revisions: [WireRevision] = WireRevision.allCases, sharing: ArmedHost? = nil
    ) throws {
        clipboard = ClipboardChannel(trace: trace)
        let wantsAudio = audioEnabled && features.contains(.audioOpusV1) && source is AudioFrameSource
        audio = wantsAudio ? try? AudioSender(trace: trace) : nil
        if wantsAudio && audio == nil { trace.mark(.audioUnavailable) }
        var offers = Capabilities.phone.union(trace.metrics == nil ? [] : .metrics)
            .union(features.intersection(.extensionsV2))
        if audio == nil { offers.remove(.audioOpusV1) }
        if offers.contains(.pathStatsV1) { offers.insert(.viaOverlay) }
        if (source as? LiveDisplaySource)?.canSwitchDisplays != true { offers.remove(.multiDisplay) }
        supported = offers
        self.source = source
        self.profile = profile
        self.trace = trace
        currentGeometry = Locked(try Geometry(nonce(), width: spec.width, height: spec.height))
        var options = tuning
        let localOnly = lan?.loopback == true
        options.limitNetworkBursts = !localOnly
        self.preferHEVC = preferHEVC
        loopback = localOnly
        let policy = PathController(
            ceilingMbps: spec.mbps, overlay: lan?.overlay ?? true, fps: spec.fps, loopback: localOnly)
        options.wanBudget = policy.budget
        ownerSpec = spec
        requested = spec
        self.tuning = options
        state = Locked(State(policy: policy))
        encoders = Locked(try VideoEncoder(spec, tuning: options))
        appliedKbps = policy.targetKbps
        appliedWAN = policy.budget != nil
        trace.metrics?.configure(spec)
        sharingGeneration = sharing?.generation
        approval = sharing?.approval
        if let sharing {
            guard sharing.lan == lan, sharing.peer == peer else { throw Fault.unauthorized }
            listener = sharing.listener
        } else {
            guard let lan, let identity else { throw Fault.unauthorized }
            listener = try QUICHost(
                lan: lan, port: port, identity: identity, peer: peer, advertise: advertise, revisions: revisions)
        }
        // An inactive dispatch source cannot be released if initialization throws.
        let watchdog = DispatchQueue(label: "nearview.watchdog", qos: .userInteractive)
        monitor = DispatchSource.makeTimerSource(queue: watchdog)
        restore = DispatchSource.makeTimerSource(queue: watchdog)
        state.withLock {
            $0.refresh.request()
        }
        trace.features.path.update(policy.statistics)
        trace.mark(.bitrate, count: currentRate)
        worker = LatestWorker(label: "nearview.encode") { [weak self] frame in self?.encode(frame) }
        monitor.schedule(deadline: .now() + 0.05, repeating: .milliseconds(50))
        monitor.setEventHandler { [weak self] in self?.tick() }
        monitor.resume()
        restore.setEventHandler { [weak self] in self?.settle(at: Mono.ns) }
        restore.resume()
    }
    public func start() {
        guard sharingGeneration == nil, begin() else { return }
        listener.onReady = { [weak self] p in self?.onListening?(p) }
        listener.onFailure = { [weak self] reason in self?.stop(reason) }
        listener.onAccept = { [weak self] link in
            guard let self else {
                link.close()
                return
            }
            self.accept(link)
        }
        listener.start()
    }
    private func begin() -> Bool {
        state.withLock { s in
            guard !s.closed, !s.active else { return false }
            s.active = true
            return true
        }
    }
    func attach(_ link: QUICLink) {
        guard sharingGeneration != nil, begin() else {
            link.close()
            return
        }
        accept(link)
    }
    private func accept(_ link: QUICLink) {
        let admitted = state.withLock { s in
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
    private func tick() {
        let s = state.snapshot
        let now = Mono.ns
        guard !s.closed, s.active else { return }
        if let link = s.link {
            if now - min(now, s.lastRTT) >= 100_000_000, let sample = link.activePath {
                state.withLock { current in
                    guard !current.closed else { return }
                    current.policy.sample(sample, at: now, active: !current.cadence.idle)
                    current.lastRTT = now
                    trace.features.path.observe(sample)
                    trace.features.path.update(current.policy.statistics)
                }
            }
            let last = max(s.firstAuth, s.lastContact)
            if now >= last && now - last > 4_000_000_000 {
                stop(.timeout)
                return
            }
            if let oldest = s.pending.values.map(\.started).min(), now >= oldest, now - oldest > 2_000_000_000 {
                stop(.timeout)
                return
            }
        }
        onTick?(now)
        if s.cadence.caches || s.retry != nil || s.scaled { settle(at: now) }
        if source is ScreenCaptureKitSource {
            state.withLock { current in
                guard !current.closed, let requests = current.displayRequests else { return }
                let next = current.motion.cadence(ownerSpec.fps, wan: current.policy.budget != nil,
                                                  kbps: current.policy.targetKbps, at: now)
                guard current.captureFPS != next else { return }
                current.captureFPS = next
                requests.yield(())
            }
        }
    }
    /// Keep the original preset on LAN. On WAN request RealTime rate
    /// control because low-latency hardware can decline the peak window.
    public static func preferredPreset(
        _ requested: MediaPreset, automatic: Bool, wan: Bool,
        offered: Capabilities
    ) -> MediaPreset {
        let hevc = offered.contains(.hevc) && (requested.hevc || (wan && automatic))
        if wan { return hevc ? .hevcRealtime : .h264Realtime }
        return requested.hevc && !hevc ? .h264Realtime : requested
    }

    /// Called before capture and, on a class change, by the serial encoder
    /// worker. A replacement begins a fresh reference chain at the same geometry.
    private func selectEncoder(for offer: Capabilities, budget: WANBudget?) throws {
        let desired = Self.preferredPreset(
            requested.preset, automatic: preferHEVC,
            wan: budget != nil, offered: offer)
        // Build with the new rate window before PrepareToEncode. On some
        // hardware a live LAN → WAN property change leaves the old reservoir
        // in force and even the next predicted picture can exceed the cap.
        guard desired != spec.preset || (budget != nil) != appliedWAN
            || requested.width != spec.width || requested.height != spec.height || requested.mbps != spec.mbps else { return }
        var options = tuning
        options.wanBudget = budget
        func create(_ preset: MediaPreset) throws -> VideoEncoder {
            let candidate = try VideoSpec(
                width: requested.width, height: requested.height,
                fps: requested.fps, mbps: requested.mbps, preset: preset, fullRange: requested.fullRange)
            return try VideoEncoder(candidate, tuning: options)
        }
        let chosen: VideoEncoder
        if let preferred = try? create(desired) { chosen = preferred } else { chosen = try create(.h264Realtime) }
        resetMotionEncoder()
        encoders.withLock { $0 = chosen }
        appliedKbps = budget?.kbps ?? requested.mbps * 1000
        appliedWAN = budget != nil
        trace.metrics?.configure(chosen.spec)
    }

    private func receive(_ p: Packet) throws {
        let now = Mono.ns
        guard !state.snapshot.closed else { throw Fault.closed }
        if p.kind == .hello || p.kind == .sharing {
            guard let link = state.snapshot.link, session == 0 else { throw Fault.state }
            let capabilities: Capabilities
            if p.kind == .hello {
                guard state.snapshot.challenge == nil else { throw Fault.state }
                capabilities = link.revision.offer(try Capabilities(wire: p.body))
                // Clear a mismatched binding at authenticated admission, even
                // for a viewer that never asks to use the input channel.
                if let sharingGeneration {
                    _ = approval?.permits(sharingGeneration, peer: link.pinnedPeer.display)
                }
                if link.isDirect {
                    guard sharingGeneration != nil, capabilities.contains([.feedbackStreamV1, .sessionStateV1]),
                        supported.contains([.feedbackStreamV1, .sessionStateV1])
                    else { throw Fault.unsupported }
                }
                if let sharingGeneration, capabilities.contains(.sessionStateV1), supported.contains(.sessionStateV1) {
                    state.withLock { $0.challenge = (p.session, capabilities) }
                    let challenge = try Packet(.sharing, session: p.session, id: 1, body: words(sharingGeneration))
                    guard link.send(challenge) else { throw Fault.transport }
                    return
                }
            } else {
                guard let sharingGeneration, let challenge = state.snapshot.challenge, challenge.0 == p.session,
                    p.body == words(sharingGeneration)
                else { throw Fault.unauthorized }
                capabilities = challenge.1
            }
            // A route hint never changes address checks, TLS pins or the control lease.
            let budget = state.withLock { s in
                if let sample = link.activePath {
                    s.policy.sample(sample, at: now)
                    s.lastRTT = now
                    trace.features.path.observe(sample)
                } else if !link.isDirect && capabilities.contains(.viaOverlay) && supported.contains(.viaOverlay) {
                    s.policy.requireOverlay()
                }
                return s.policy.budget
            }
            try selectEncoder(for: capabilities, budget: budget)
            trace.features.path.update(path)
            trace.recordPath()
            let capability = try link.revision.negotiate(capabilities, supported: supported, spec: spec)
            let reply = try link.revision.reply(session: p.session, geometry: geometry, selected: capability)
            let cadence = VideoCadence(profile: profile, features: capability)
            try state.withLock { s in
                guard !s.closed, s.session == 0 else { throw Fault.state }
                s.session = p.session
                s.negotiated = capability
                s.cadence = cadence
                s.lastContact = now
                s.acceptsInput = capability.contains(.interaction)
                if s.acceptsInput { s.awaitingPicture = 0 }
                s.metrics = capability.contains(.metrics)
            }
            trace.metrics?.begin(at: now)
            // Even without idle counters, unchanged callbacks must not keep
            // pushing a negotiated text refinement's dwell into the future.
            source.cursor.suppressUnchanged(cadence.caches)
            if capability.contains(.clipboardTextV1) { try link.enableClipboard() }
            clipboard.bind(session: p.session, negotiated: capability) { [weak link] in link?.send($0) ?? false }
            if capability.contains(.audioOpusV1), let audio, let audioSource = source as? AudioFrameSource {
                trace.features.audio.connected(false)
                link.onAudioStream = { [weak audio] channel in audio?.accept(channel, session: p.session) }
                listener.enableAudio(for: link)
                audioSource.setAudioSink { [weak audio] in audio?.capture($0) }
            }
            if capability.contains(.feedbackStreamV1) {
                let session = p.session
                try link.enableFeedback(
                    session: session, receive: { [weak self] in try self?.receive($0) },
                    ready: { [weak self] in
                        guard let self, !self.state.snapshot.closed else { return }
                        self.onViewing?(session)
                    })
                listener.enableFeedback(for: link)
            }
            guard link.send(reply) else { throw Fault.transport }
            if !capability.contains(.feedbackStreamV1) { onViewing?(p.session) }
            state.withLock { s in
                guard !s.closed else { return }
                s.captureStart = Task { [weak self] in
                    guard let self, !Task.isCancelled, !self.state.snapshot.closed else { return }
                    do {
                        let displays = capability.contains(.multiDisplay) ? self.source as? LiveDisplaySource : nil
                        if displays != nil || self.source is ScreenCaptureKitSource || (capability.allowsQualityOffer && self.source is ResizableSource) {
                            try await self.runCapture(displays, link: link)
                        } else { try await self.startCapture() }
                    } catch is CancellationError {
                        return
                    } catch { self.stop(.hardware) }
                }
            }
            return
        }
        try state.withLock { s in
            guard !s.closed, s.session == p.session else { throw Fault.stale }
            s.lastContact = now
        }
        switch p.kind {
        case .selectDisplay:
            let selection = try SelectDisplay(wire: p.body)
            let snapshot = state.snapshot
            guard snapshot.negotiated.contains(.multiDisplay) else { throw Fault.unsupported }
            // A click in a menu that was open during hot-plug is benign.
            if let inventory = snapshot.inventory, inventory.version == p.id, inventory.list.permits(selection.id) {
                state.withLock { $0.requestedDisplay = selection.id }
                fence()
                snapshot.displayRequests?.yield(())
            }
        case .selectQuality:
            guard let raw = p.body.first, let quality = ViewingQuality(rawValue: raw),
                state.snapshot.quality != nil else { throw Fault.unsupported }
            guard p.id == geometry.generation else { return }
            request(quality)
        case .pictureReady:
            guard state.snapshot.quality != nil else { throw Fault.unsupported }
            state.withLock { s in
                guard !s.switching, p.id == geometry.generation, let first = s.awaitingPicture, first > 0 else { return }
                s.awaitingPicture = nil
            }
        case .ack:
            let quiet = try state.withLock { s in
                guard let thermal = p.body.first, thermal <= 3, let sent = s.pending.removeValue(forKey: p.id),
                    now >= sent.started
                else { throw Fault.malformed }
                if s.quality == nil, let first = s.awaitingPicture, first != 0, p.id >= first { s.awaitingPicture = nil }
                s.thermal = Int(thermal)
                let elapsed = now - sent.started
                let writing = sent.written.map { $0 - min(sent.started, $0) } ?? sent.pacingNS
                s.ackMS = Double(elapsed - min(elapsed, writing)) / 1e6
                // A cold decoder and a large intra picture are poor RTT probes.
                if s.link?.isDirect != true && !sent.sync && (!loopback || s.negotiated.contains(.viaOverlay)) {
                    s.policy.sample(s.ackMS, at: now)
                    s.lastRTT = now
                    trace.features.path.update(s.policy.statistics)
                }
                wakeLatest(&s)
                return (s.pending.isEmpty || s.roomForReturn) && (s.scaled || s.restored) && !s.motion.constrained(at: now)
            }
            // Do not add an entire watchdog period after a delayed last ACK.
            if quiet { settle(at: now) }
        case .probe, .metricsProbe:
            state.withLock { $0.lastProbe = now }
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
            if negotiated.exchangesStatistics {
                try send(.featureStats, id: p.id, body: trace.features.local().wire)
            }
            if supportsPause { try sendPipeline(id: p.id) }
            if negotiated.exchangesAudioStatus, let report = trace.features.audio.local {
                try send(.audioStats, id: p.id, body: report.wire)
            }
            state.withLock { s in
                if s.link?.isDirect != true, now - min(s.lastRTT, now) > 500_000_000,
                    let ms = s.link?.qualitySample.rtt, ms > 0
                {
                    s.policy.sample(ms, at: now, active: !s.cadence.idle)
                    s.lastRTT = now
                }
                trace.features.path.update(s.policy.statistics)
            }
            trace.recordPath()
            if negotiated.contains(.pathStatsV1), let report = trace.features.path.local {
                try send(.pathStats, id: p.id, body: report.wire)
            }
        case .audioStats:
            guard negotiated.exchangesAudioStatus else { throw Fault.unsupported }
            trace.features.audio.receive(try AudioStatistics(wire: p.body, from: .viewer))
        case .pathStats:
            guard negotiated.contains(.pathStatsV1) else { throw Fault.unsupported }
            let report = try PathStatistics(wire: p.body, from: .viewer)
            trace.features.path.receive(report)
            if report.measured && state.snapshot.link?.isDirect != true {
                state.withLock { s in
                    s.policy.sample(Double(report.latestUS) / 1000, at: now, active: !s.cadence.idle)
                    s.lastRTT = now
                    trace.features.path.update(s.policy.statistics)
                }
            }
        case .textConsent, .textPayload:
            try clipboard.receive(p)
        case .pipeline:
            guard supportsPause else { throw Fault.unsupported }
            let sample = try PipelineSample(wire: p.body)
            trace.features.pipeline.receive(sample)
            if !sample.datagrams { trace.features.pipeline.lane(false) }
        case .featureStats:
            guard negotiated.exchangesStatistics else { throw Fault.unsupported }
            trace.features.receive(try FeatureStatistics(wire: p.body))
            if negotiated.allowsQualityOffer,
                p.id & ~UInt64(1) == PipelineSample.offer, !supportsPause, let link = state.snapshot.link {
                let enabled = p.id & 1 == 1 && link.supportsPointer && onPointer != nil
                trace.features.pipeline.lane(enabled)
                if enabled { link.readPointers { [weak self] move in self?.onPointer?(move) } }
                try sendPipeline(id: p.id)
                state.withLock { $0.pipeline = true }
            }
            if negotiated.allowsQualityOffer, let offer = ViewingQuality(offer: p.id),
                negotiated.contains(.multiDisplay) || source is ResizableSource,
                state.snapshot.wanted == nil {
                request(offer)
            }
        case .refresh:
            state.withLock {
                $0.refresh.request()
                $0.reportedLoss = true
            }
        case .close: stop()
        case .heartbeat, .release, .input, .motion, .viewerInput:
            guard p.kind != .viewerInput || supportsPause else { throw Fault.unsupported }
            if let onControl { try onControl(p) } else if p.kind != .release { throw Fault.unauthorized }
        default: throw Fault.unauthorized
        }
    }
    private func startCapture() async throws {
        try Task.checkCancellation()
        try await self.source.start(
            deliver: { [weak self] frame in self?.accept(frame) },
            failure: { [weak self] _ in self?.stop(.hardware) })
    }

    private func request(_ quality: ViewingQuality) {
        let queue = state.withLock { s -> AsyncStream<Void>.Continuation? in
            guard !s.closed, s.wanted != quality else { return nil }
            s.wanted = quality
            return s.displayRequests
        }
        queue?.yield(())
    }

    private func fence() {
        state.withLock { s in
            s.switching = true
            s.latest = nil
            s.retry = nil
            s.retries = 0
            s.deferredAt = nil
        }
        // The ledger is drained before waiting for a slow filter or encoder.
        onDisplayChange?()
    }

    private func runCapture(_ displays: LiveDisplaySource?, link: QUICLink) async throws {
        while !link.feedbackReady {
            try await Task.sleep(for: .milliseconds(10))
            guard !state.snapshot.closed else { throw CancellationError() }
        }
        // Let a current viewer send its initial offer. No extra round trip
        // is mandatory and an older peer can keep streaming indefinitely.
        if negotiated.allowsQualityOffer {
            for _ in 0..<12 {
                if state.snapshot.wanted != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let (requests, queue) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        state.withLock { $0.displayRequests = queue }
        let notify = { [weak self] in
            guard let self, !self.state.snapshot.closed else { return }
            self.fence()
            queue.yield(())
        }
        displays?.onDisplayLoss = notify
        let monitor = displays.map { _ in DisplayMonitor(changed: notify) }
        defer {
            withExtendedLifetime(monitor) {}
            displays?.onDisplayLoss = nil
            queue.finish()
        }
        try await refresh(displays, preferred: nil)
        try await startCapture()
        for await _ in requests {
            try Task.checkCancellation()
            let preferred = state.withLock { s in
                let selection = s.requestedDisplay
                s.requestedDisplay = nil
                return selection
            }
            if preferred == nil && state.snapshot.switching { try await Task.sleep(for: .milliseconds(80)) }
            let next = state.snapshot
            if preferred != nil || next.switching || next.wanted != next.quality?.preset {
                try await refresh(displays, preferred: preferred)
            }
            if let source = source as? ScreenCaptureKitSource, next.captureFPS > 0 {
                try await source.setFPS(next.captureFPS)
            }
        }
    }

    private func refresh(_ displays: LiveDisplaySource?, preferred: UInt32?) async throws {
        for attempt in 0..<5 {
            try Task.checkCancellation()
            guard !state.snapshot.closed else { throw CancellationError() }
            do {
                let list = try await displays?.inventory(preferred: preferred)
                let old = state.snapshot
                let d = list?.active
                let quality = old.wanted
                let displayChanged = old.inventory?.list.active != d || displays?.needsDisplayRepair == true
                if displayChanged || old.switching || quality != old.quality?.preset {
                    let size: PixelSize
                    if let d { size = try PixelSize(d.pixelWidth, d.pixelHeight) }
                    else if let single = source as? ResizableSource { size = try single.backingSize }
                    else { throw Fault.state }
                    let next = try size.spec(like: ownerSpec, quality: quality)
                    if !old.switching { fence() }
                    worker.drained()
                    try Task.checkCancellation()
                    if let displays, let d { try await displays.activate(d, spec: next) }
                    else if let single = source as? ResizableSource { try await single.resize(next) }
                    try Task.checkCancellation()
                    resetMotionEncoder()
                    requested = next
                    let budget = state.withLock { s in
                        s.policy.setCeiling(next.mbps)
                        trace.features.path.update(s.policy.statistics)
                        return s.policy.budget
                    }
                    try selectEncoder(for: negotiated, budget: budget)
                    sent = nil
                    let previous = geometry
                    let replace = old.inventory != nil || old.quality != nil || old.encodedID != 0
                        || previous.width != next.width || previous.height != next.height
                    let updated = try replace ? Geometry(nonce(), width: next.width, height: next.height) : previous
                    let report = try quality.map {
                        try QualityStatus(preset: $0, capture: size, coded: PixelSize(next.width, next.height),
                                          ceilingMbps: next.mbps, detail: $0 == .dataSaver ? .off : .pending)
                    }
                    // Status is ordered with geometry on the primary lane. Until
                    // the offer arrives, only legacy-sized pictures are legal.
                    try statusOrder.withLock { _ in
                        currentGeometry.withLock { $0 = updated }
                        state.withLock { $0.quality = report }
                        trace.features.quality.withLock { $0 = report }
                        if let report { try send(.qualityStatus, id: updated.generation, body: report.wire) }
                    }
                    if replace {
                        try send(.geometry, id: updated.generation, body: updated.wire)
                        if let d, displayChanged {
                            let event = try DisplaySwitched(id: d.id, width: d.pixelWidth, height: d.pixelHeight,
                                                            scaleFactor: d.scaleFactor)
                            try send(.displaySwitched, id: updated.generation, body: event.wire)
                        }
                    }
                    state.withLock { s in
                        s.motion = MotionBudget()
                        s.scaled = false
                        s.restored = false
                        s.latestDisplay = d?.id
                        s.awaitingPicture = 0
                        s.needsSync = true
                        let mode: QualityProfile = quality == .dataSaver ? .dataSaver : profile
                        s.cadence = VideoCadence(profile: mode, features: s.negotiated)
                        source.cursor.suppressUnchanged(s.cadence.caches)
                        s.switching = false
                    }
                    if let displays { displays.resumeVideo() }
                    else { (source as? ResizableSource)?.resumeVideo() }
                }
                onDisplayReady?()
                if let list, let d {
                    let version = nonce()
                    state.withLock { $0.inventory = (version, list) }
                    onActiveDisplay?(list.label(for: d))
                    try send(.displayInventory, id: version, body: list.wire)
                }
                return
            } catch {
                guard attempt < 4, !state.snapshot.closed, !Task.isCancelled else { throw error }
                try await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private func detail(_ phase: DetailState, for id: UInt64) {
        do {
            try statusOrder.withLock { _ in
                let report = state.withLock { s -> QualityStatus? in
                    guard !s.closed, !s.switching, s.latest?.id == id, var current = s.quality,
                        current.detail != .off, current.detail != phase else { return nil }
                    current.detail = phase
                    s.quality = current
                    return current
                }
                if let report {
                    trace.features.quality.withLock { $0 = report }
                    try send(.qualityStatus, id: geometry.generation, body: report.wire)
                }
            }
        } catch { stop(.transport) }
    }

    private func accept(_ frame: RawFrame) {
        state.withLock { s in
            guard !s.closed, !s.switching else { return }
            if s.cadence.activity(dirty: true, at: Mono.ns) { trace.mark(.videoActive) }
            if s.retry != nil {
                trace.mark(.dropped, s.latest?.id)
                trace.dropForFreshness(.host)
            }
            // Even a legacy viewer needs the current ID for pre-encode admission.
            s.latest = frame
            s.retry = nil
            s.deferredAt = nil
            s.retries = 0
            if worker.put(Job(frame: frame, reason: .capture)) { trace.dropForFreshness(.host) }
        }
    }
    /// Called only after the authority has accepted a real input packet.
    public func noteInput(motion: Bool = true, endDrag: Bool = false) {
        state.withLock { s in
            guard !s.closed, s.acceptsInput else { return }
            let now = Mono.ns
            if endDrag {
                s.motion.endDrag()
                if s.scaled { restore.schedule(deadline: .now()) }
            } else if motion {
                s.motion.input(at: now)
                if s.scaled { restore.schedule(deadline: .now() + .nanoseconds(Int(MotionBudget.hold))) }
            }
            if s.cadence.activity(dirty: false, at: now) { trace.mark(.videoActive) }
        }
    }
    /// The watchdog does no pixel work. A dirty frame always enters the worker
    /// immediately, even if a settle check raced its capture callback.
    private func wakeLatest(_ s: inout State) {
        guard !s.closed, let reason = s.retry, let latest = s.latest, s.sending == nil,
            s.pending.count < s.policy.sendLimit
        else { return }
        s.retry = nil
        worker.put(Job(frame: latest, reason: reason))
    }
    private func settle(at now: UInt64) {
        var deferred: UInt64?
        state.withLock { s in
            guard !s.closed, !s.switching, let still = s.latest,
                s.pending.isEmpty || (s.roomForReturn && !s.motion.constrained(at: now)) else { return }
            if let reason = s.retry {
                s.retry = nil
                worker.put(Job(frame: still, reason: reason))
                return
            }
            guard s.encodedID == still.id else { return }
            let reason: Job.Reason
            if s.scaled && !s.motion.constrained(at: now) {
                // Even a perfectly static screen needs a native sync after a
                // scaled drag. Keep the still pass armed for the residual.
                reason = .recovery
            } else if s.reportedLoss {
                guard s.refresh.consume(at: now) else { return }
                reason = .recovery
            } else {
                switch s.cadence.due(at: now, restored: s.restored) {
                case .wait:
                    if s.restored, let deadline = s.cadence.restoredDeadline, deadline > now {
                        restore.schedule(deadline: DispatchTime(uptimeNanoseconds: deadline))
                    }
                    return
                case .idle:
                    s.cadence.enterIdle()
                    trace.mark(.videoIdle)
                    return
                case .refine:
                    if s.needsSync {
                        reason = .recovery
                        break
                    }
                    guard s.policy.allowsRefinement else {
                        // Leave the quiet interval armed across real congestion.
                        // The next clear sample reopens it even without motion.
                        if s.deferredAt == nil {
                            trace.mark(.refinementDeferred)
                            s.deferredAt = now
                            deferred = still.id
                        }
                        return
                    }
                    reason = .refine
                }
            }
            guard let id = source.cursor.repeatAfter(still.id) else {
                if reason == .recovery { s.refresh.request() }
                return
            }
            if reason != .refine {
                s.reportedLoss = false
                // A new capture can supersede this job before it runs. It must
                // still repair the decoder's missing reference.
                s.needsSync = true
            }
            s.retries = 0
            let repeatFrame = RawFrame(id: id, pixel: still.pixel, displayNS: Mono.ns)
            s.latest = repeatFrame
            worker.put(Job(frame: repeatFrame, reason: reason))
        }
        if let deferred { detail(.deferred, for: deferred) }
    }
    private struct Permit {
        let force: Bool, rate: Int, budget: WANBudget?, timed: Bool, motionSize: PixelSize?, restoring: Bool
    }

    private func permit(_ job: Job, at now: UInt64) -> Permit? {
        let snapshot = state.snapshot
        let transport = snapshot.link?.qualitySample ?? (rtt: 0, loss: 0)
        let thermal = max(snapshot.thermal, ProcessInfo.processInfo.thermalState.rawValue)
        return state.withLock { s in
            guard !s.closed, !s.switching, s.session != 0 else { return nil }
            let oldest = s.pending.values.map(\.expected).min() ?? now
            let waiting = Double(now - min(oldest, now)) / 1e6
            let rawAge = Double(now - min(now, job.frame.displayNS)) / 1e6
            let pathRTT = transport.rtt > 0 ? transport.rtt : s.ackMS
            let outgoing = s.sending.flatMap { s.pending[$0] }?.expected ?? now
            let queue = s.policy.backlog(
                waitingMS: waiting, overdueMS: Double(now - min(now, outgoing)) / 1e6,
                fallbackRTT: pathRTT)
            if job.reason == .capture {
                let captureAge = s.retries > 0 || s.policy.budget != nil ? 0 : rawAge
                let feedback = Feedback(
                    rttMS: pathRTT, ageMS: max(captureAge, queue),
                    loss: max(transport.loss, s.reportedLoss ? 0.02 : 0), thermal: thermal)
                s.policy.pressure(feedback, at: now)
                if s.sending != nil || s.pending.count >= s.policy.sendLimit || queue >= 1000 / Double(ownerSpec.fps) {
                    s.motion.observe(costNS: 1_000_000_000, fps: ownerSpec.fps, at: now)
                }
            }
            let budget = s.policy.budget
            let newest = s.latest?.id ?? job.frame.id
            guard s.sending == nil, newest == job.frame.id else { return nil }
            let moving = job.reason == .capture && s.motion.constrained(at: now)
            let size = moving && s.pipeline && s.awaitingPicture == nil && motionPath != .disabled
                ? s.quality?.motionSize : nil
            let switchingSize = s.scaled != (size != nil)
            let sync = s.needsSync || switchingSize
            let restoring = switchingSize && size == nil
            if let budget {
                let outstanding = s.pending.values.reduce(0) { $0 + $1.bytes }
                guard s.pending.count < s.policy.sendLimit, queue < 35,
                    s.policy.canSend(inFlightBytes: outstanding),
                    s.pacer.available(budget, at: now, recovery: sync && !restoring)
                else { return nil }
                if sync && !s.pending.isEmpty && !(restoring && s.roomForReturn) { return nil }
            } else if s.pending.count >= s.policy.sendLimit {
                return nil
            }
            if job.reason == .refine {
                if (budget != nil) != appliedWAN { s.needsSync = true }
                if !s.policy.allowsRefinement || sync { return nil }
            }
            let refresh = job.reason == .capture && s.refresh.consume(at: now)
            if refresh { s.reportedLoss = false }
            var rate = s.policy.targetKbps
            if moving {
                rate = s.motion.rate(rate, preset: s.quality?.preset ?? .balanced, at: now)
            } else if s.restored && job.reason == .refine, let budget {
                // Bound the reservoir increase from the smaller native IDR.
                // A jump straight to the full rate can overshoot the 60 ms
                // residual budget and invalidate its prediction chain.
                rate = WANBudget(kbps: budget.kbps * 55 / 100).kbps
            }
            return Permit(force: refresh || sync || job.reason == .recovery, rate: rate,
                          budget: budget, timed: s.metrics, motionSize: size, restoring: restoring)
        }
    }

    private func discard(_ job: Job, brokenChain: Bool = false, skippedByEncoder: Bool = false) {
        var skipped = false
        let replaced = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            if brokenChain {
                if !s.needsSync { trace.mark(.recoveryRequested) }
                s.needsSync = true
            }
            if job.reason == .refine {
                guard s.latest?.id == job.frame.id else { return true }
                s.encodedID = job.frame.id
                // A missed permit has not touched the reference chain. Leave
                // the pass armed. A discarded prediction cannot be retried
                // against a reference the viewer has never seen.
                if brokenChain || skippedByEncoder {
                    s.cadence.refined()
                    skipped = true
                    trace.mark(.refinementSkipped)
                }
                return false
            }
            if s.latest?.id == job.frame.id && s.retries < 8 {
                s.retry = job.reason
                s.retries += 1
                return false
            }
            return true
        }
        if skipped { detail(.skipped, for: job.frame.id) }
        if replaced {
            trace.mark(.dropped, job.frame.id)
            trace.dropForFreshness(.host)
        } else if job.reason == .refine && (brokenChain || skippedByEncoder) {
            trace.mark(.dropped, job.frame.id)
            trace.metrics?.drop(.host)
        }
    }

    private func encode(_ job: Job) {
        var frame = job.frame
        let now = Mono.ns
        guard !state.snapshot.closed else { return }
        trace.mark(.queue, frame.id, count: pending)
        guard let permit = permit(job, at: now) else {
            discard(job)
            return
        }
        do {
            if (permit.budget != nil) != appliedWAN {
                try selectEncoder(for: negotiated, budget: permit.budget)
            }
            var encoder = self.encoder
            if let size = permit.motionSize {
                if motionEncoder == nil {
                    motionEncoder = try MotionEncoder(
                        size: size, base: encoder.spec, format: CVPixelBufferGetPixelFormatType(frame.pixel),
                        kbps: permit.rate, wan: permit.budget != nil, lowLatency: motionPath == .preferred)
                }
                guard let motionEncoder,
                      let converted = try motionEncoder.convert(frame, kbps: permit.rate, wan: permit.budget != nil)
                else { discard(job); return }
                encoder = motionEncoder.encoder
                frame = converted
            } else if permit.restoring, let budget = permit.budget {
                // An idle encoder can spend several pictures' credit on its
                // next sync. Start a bounded native chain with ~50 ms of
                // credit, leaving room for the normal still-text residual.
                motionEncoder = nil
                prepareStill(budget)
                encoder = self.encoder
                warmedRate = nil
            } else if permit.rate != appliedKbps || (permit.budget != nil) != appliedWAN {
                try encoder.setTarget(kbps: permit.rate, wan: permit.budget != nil)
                appliedKbps = permit.rate
                appliedWAN = permit.budget != nil
                trace.mark(.bitrate, count: (permit.rate + 500) / 1000)
                trace.features.path.update(path)
                trace.recordPath()
            }
            if job.reason == .capture { detail(.pending, for: frame.id) }
            trace.mark(.f3, frame.id)
            let encodeStart = Mono.ns
            var unit =
                try job.reason == .refine
                ? encoder.refine(frame, activeRate: max(1, permit.rate / 1000))
                : encoder.encode(frame, forceIDR: permit.force)
            if let budget = permit.budget {
                trace.mark(.wanBudget, count: budget.windowBytes)
                guard
                    let fitted = try BoundedVideo.fit(
                        unit, frame: frame, encoder: encoder, budget: budget,
                        refinement: job.reason == .refine, trace: trace)
                else {
                    if permit.motionSize != nil { downgradeMotion() }
                    discard(job, brokenChain: true)
                    return
                }
                unit = fitted
            }
            let encodeEnd = Mono.ns
            trace.mark(.f4, frame.id, count: unit.bytes.count)
            if let metrics = trace.metrics, metrics.localHost.hardware == nil { metrics.setEncoder(encoder.hardware) }
            guard let config = encoder.config, !permit.force || unit.sync else { throw Fault.format }
            let reserved = try state.withLock { s -> Bool in
                guard !s.closed else { throw Fault.closed }
                let started = Mono.ns
                var pacing: UInt64 = 0
                if let budget = permit.budget {
                    let outstanding = s.pending.values.reduce(0) { $0 + $1.bytes }
                    guard budget.admits(bytes: unit.bytes.count, outstanding: outstanding) else { return false }
                    if job.reason == .refine && s.latest?.id != frame.id { return false }
                    if !unit.sync, let latest = s.latest, latest.id > frame.id,
                        started - min(started, now) > 33_000_000
                    {
                        return false
                    }
                    guard s.pacer.charge(unit.bytes.count, budget: budget, at: started, sync: unit.sync) else {
                        return false
                    }
                    let bytes = unit.bytes.count + Packet.header + (permit.timed ? 17 : 9)
                    let paced = (bytes - 1) / budget.quantum * budget.quantum
                    pacing = budget.durationNS(bytes: paced)
                }
                if job.reason == .capture && !unit.sync {
                    s.motion.observe(costNS: encodeEnd - encodeStart + pacing, fps: ownerSpec.fps, at: started)
                }
                if !s.scaled && permit.motionSize != nil {
                    restore.schedule(deadline: .now() + .nanoseconds(Int(MotionBudget.hold)))
                }
                s.scaled = permit.motionSize != nil
                s.restored = permit.restoring
                s.publishedSpec = config.spec
                s.sending = unit.id
                trace.features.pipeline.queue(1)
                s.pending[unit.id] = Flight(
                    started: started, pacingNS: pacing, sync: unit.sync, bytes: unit.bytes.count)
                s.encodedID = unit.id
                if job.reason == .refine, s.latest?.id == frame.id {
                    s.cadence.refined()
                    s.deferredAt = nil
                }
                if unit.sync {
                    s.needsSync = false
                    if s.awaitingPicture == 0 { s.awaitingPicture = unit.id }
                }
                return true
            }
            guard reserved else {
                discard(job, brokenChain: true)
                return
            }
            trace.features.pipeline.frame(since: encodeStart, at: encodeEnd)
            // Only the accepted attempt is an encoded capture. A retry can
            // produce several units for one ID, including a replacement IDR.
            if job.reason == .capture { trace.mark(.encoded, frame.id) }
            if config != sent {
                guard unit.sync else { throw Fault.format }
                trace.metrics?.configure(config.spec)
                try send(.config, id: unit.id, body: config.wire)
                sent = config
            }
            sequence += 1
            trace.mark(.f5, unit.id)
            let media = unit.payload(sequence: sequence, sourceNS: permit.timed ? frame.displayNS : nil)
            let id = unit.id
            try send(permit.timed ? .timedPicture : .picture, id: id, body: media, budget: permit.budget) {
                [weak self, trace] in
                trace.mark(.f6, id)
                guard let self else { return }
                self.state.withLock { s in
                    if s.sending == id {
                        // Charge overdue *active* writes for backpressure.
                        // Once written, measure feedback age from completion.
                        s.pending[id]?.written = Mono.ns
                        s.sending = nil
                        trace.features.pipeline.queue(0)
                    }
                    self.wakeLatest(&s)
                    if s.roomForReturn && !s.motion.constrained(at: Mono.ns) {
                        self.restore.schedule(deadline: .now())
                    }
                }
            }
            trace.mark(.videoBytes, count: unit.bytes.count)
            if permit.motionSize != nil, unit.sync, let budget = permit.budget, !state.snapshot.closed {
                prepareStill(budget)
            }
            if job.reason == .refine {
                trace.mark(.refined, unit.id)
                detail(.refined, for: unit.id)
            }
        } catch EncodeDisposition.skipped {
            trace.mark(.encoderSkipped)
            if permit.motionSize != nil && permit.force { downgradeMotion() }
            discard(job, brokenChain: permit.force, skippedByEncoder: true)
        } catch {
            if permit.motionSize != nil, state.snapshot.sending != frame.id {
                // An optional scale or hardware profile failed before admission.
                // Preserve the established stream and retry with a fresh sync.
                downgradeMotion()
                discard(job, brokenChain: true)
            } else { stop(error as? Fault ?? .hardware) }
        }
    }
    private func downgradeMotion() {
        motionEncoder = nil
        motionPath = motionPath == .preferred ? .bounded : .disabled
    }
    public func send(
        _ kind: Kind, id: UInt64, body: Data = Data(), budget: WANBudget? = nil, completion: (() -> Void)? = nil
    ) throws {
        let s = state.snapshot
        guard !s.closed, let link = s.link, s.session != 0 else { throw Fault.closed }
        let p = try Packet(kind, session: s.session, id: id, body: body)
        guard link.send(p, budget: budget, completion: completion) else { throw Fault.transport }
    }
    public func stop(_ why: Fault = .closed) { terminate(why, end: false) }
    func endSharing() { terminate(.closed, end: true) }

    private func terminate(_ why: Fault, end: Bool) {
        let first = state.withLock { s in
            if s.closed { return false }
            s.closed = true
            s.active = false
            s.pending.removeAll()
            s.sending = nil
            trace.features.pipeline.queue(0)
            s.latest = nil
            if s.session != 0 { trace.mark(.videoEnd) }
            return true
        }
        guard first else { return }
        let stopped = state.snapshot
        trace.metrics?.issue(.fault(why))
        monitor.cancel()
        restore.cancel()
        worker.close()
        clipboard.close()
        audio?.close()
        (source as? AudioFrameSource)?.setAudioSink(nil)
        stopped.displayRequests?.finish()
        stopped.captureStart?.cancel()
        // Revoke and empty the held-input ledger synchronously. No new
        // connections can start media while the old capture drains.
        onStop?(why)
        if end {
            let final =
                stopped.negotiated.contains(.sessionStateV1)
                ? try? Packet(.endSharing, session: stopped.session, id: 1) : nil
            listener.stop(final: final)
        } else if sharingGeneration != nil {
            stopped.link?.close(why)
        } else {
            listener.stop()
        }
        let retire = sharingGeneration != nil && !end
        Task { [source, worker, listener, onDrained] in
            await stopped.captureStart?.value
            await source.stop()
            if retire, let link = stopped.link {
                worker?.drained()
                listener.retire(link) { onDrained?() }
            }
        }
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
