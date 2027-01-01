import Foundation
import Network
import Security
import SharedProtocol

/// Membership may change while a listener is armed. Check it during TLS,
/// when routing the authenticated group, and before creating a publisher.
final class HostAccess: @unchecked Sendable {
    let peers: Locked<[Fingerprint]>
    let invitation = Locked<InvitationExchange?>(nil)
    init(_ peer: Fingerprint) { peers = Locked([peer]) }
    func permits(_ pin: Fingerprint) -> Bool { peers.snapshot.contains(pin) }
}

enum TLS {
    static let enrollmentALPN = "nearview/pair/1"
    // Negotiate the optional one-byte form factor separately from every
    // media ALPN. Old peers still exchange exactly the original 32 bytes.
    static let deviceALPN = "nearview/pair/1/device"
    static let enrollmentProtocols = [deviceALPN, enrollmentALPN]
    enum Policy {
        case session(Fingerprint, [WireRevision])
        case hosting(HostAccess, [WireRevision])
        case joining(Fingerprint, deviceHint: Bool)
        case inviting
        var protocols: [String] {
            switch self {
            case .session(_, let revisions): return revisions.map(\.rawValue)
            case .hosting(_, let revisions): return revisions.map(\.rawValue) + TLS.enrollmentProtocols
            case .joining(_, false): return [TLS.enrollmentALPN]
            case .joining(_, true), .inviting: return TLS.enrollmentProtocols
            }
        }
    }
    static let alpn = WireRevision.allCases.map(\.rawValue)
    static let queue = DispatchQueue(label: "nearview.trust", qos: .userInitiated)
    static func parameters(lan: LAN, port: NWEndpoint.Port, identity: DeviceIdentity, policy: Policy) throws
        -> NWParameters
    {
        let quic = NWProtocolQUIC.Options(alpn: policy.protocols)
        quic.direction = .bidirectional
        if lan.overlay { quic.maxUDPPayloadSize = WANBudget.payload }
        quic.initialMaxStreamsBidirectional = 1
        quic.initialMaxStreamsUnidirectional = 0
        quic.initialMaxData = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalRemote = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalLocal = 8 * 1024 * 1024
        // A shared LAN listener must allow time for the person at the host
        // to compare fingerprints. Media clients still negotiate six seconds
        // (the lower of the two limits) and retain the session watchdog.
        quic.idleTimeout = policy.protocols.contains(enrollmentALPN) ? 120_000 : 6_000
        let tls = quic.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(tls, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(tls, false)
        sec_protocol_options_set_tls_tickets_enabled(tls, false)
        sec_protocol_options_set_peer_authentication_required(tls, true)
        guard let credential = sec_identity_create(identity.value) else { throw Fault.unauthorized }
        sec_protocol_options_set_local_identity(tls, credential)
        sec_protocol_options_set_challenge_block(tls, { _, finish in finish(credential) }, queue)
        sec_protocol_options_set_verify_block(
            tls,
            { metadata, request, finish in
                let trust = sec_trust_copy_ref(request).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first
                else {
                    finish(false)
                    return
                }
                switch policy {
                case .session(let peer, _), .joining(let peer, _): finish(peer.matches(leaf))
                case .hosting(let access, let revisions):
                    guard let negotiated = sec_protocol_metadata_get_negotiated_protocol(metadata) else {
                        finish(false)
                        return
                    }
                    let name = String(cString: negotiated)
                    let pin = Fingerprint(certificate: leaf)
                    if enrollmentProtocols.contains(name) {
                        finish(access.invitation.snapshot != nil && pin.matches(leaf))
                    } else {
                        finish(revisions.contains { $0.rawValue == name } && access.permits(pin) && pin.matches(leaf))
                    }
                case .inviting:
                    // This listener accepts only a proof of invitation. The TLS client
                    // certificate is a candidate until compared and approved locally.
                    finish(Fingerprint(certificate: leaf).matches(leaf))
                }
            }, queue)
        let p = NWParameters(quic: quic)
        if !lan.tunnel { p.prohibitedInterfaceTypes = [.cellular, .other] }
        if lan.loopback { p.requiredInterfaceType = .loopback }
        #if os(iOS)
        if !lan.loopback && !lan.tunnel { p.requiredInterfaceType = .wifi }
        #endif
        p.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(lan.address), port: port)
        p.includePeerToPeer = false
        p.serviceClass = .interactiveVideo
        return p
    }
    static func verified(_ link: NWConnection, pin: Fingerprint) -> Bool {
        peer(of: link, protocols: alpn) == pin
    }
    static func peer(of link: NWConnection, protocols: [String]) -> Fingerprint? {
        guard let meta = link.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
            let name = meta.negotiatedALPN, protocols.contains(name)
        else { return nil }
        return fingerprint(meta)
    }
    static func fingerprint(_ meta: NWProtocolQUIC.Metadata) -> Fingerprint? {
        let state = Locked<Fingerprint?>(nil)
        let available = sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) {
            certificate in
            state.withLock { first in
                if first == nil {
                    first = Fingerprint(certificate: sec_certificate_copy_ref(certificate).takeRetainedValue())
                }
            }
        }
        return available ? state.snapshot : nil
    }
}

/// Start each incoming stream on its own delivery queue. Some peers send
/// stream zero before Network.framework can supply group-level metadata.
/// Only a ready stream supplies the authenticated leaf and ALPN. No reads
/// or writes occur until its owner has checked those values and the path.
final class QUICStream: @unchecked Sendable {
    let connection: NWConnection
    let queue = DispatchQueue(label: "nearview.stream", qos: .userInteractive)
    private var state: (@Sendable (NWConnection.State) -> Void)?
    private var path: (@Sendable (NWPath) -> Void)?
    private var viability: (@Sendable (Bool) -> Void)?

    init(_ connection: NWConnection) { self.connection = connection }
    func cancel() { connection.cancel() }

    /// The listener hands off its preflight observation to exactly one
    /// consumer. Install Network.framework callbacks once, replay readiness
    /// on the same serial queue, and fail closed if the stream has ended.
    func observe(state: @escaping @Sendable (NWConnection.State) -> Void,
                 path: @escaping @Sendable (NWPath) -> Void,
                 viability: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            let started = self.state != nil
            self.state = state
            self.path = path
            self.viability = viability
            if started {
                if case .ready = connection.state { state(.ready) } else { state(.cancelled) }
                return
            }
            connection.stateUpdateHandler = { [weak self] in self?.state?($0) }
            connection.pathUpdateHandler = { [weak self] in self?.path?($0) }
            connection.viabilityUpdateHandler = { [weak self] in self?.viability?($0) }
            connection.start(queue: queue)
        }
    }
}

public final class QUICLink: @unchecked Sendable {
    public static let port: UInt16 = 49514
    private let socket: QUICStream?
    private var connection: NWConnection? { socket?.connection }
    private let direct: (any DirectTransport)?
    private let lane: StreamLane
    private let writer = DispatchQueue(label: "nearview.peer.write", qos: .userInitiated)
    public var supportsPointer: Bool { direct?.supportsPointer == true }
    public func sendPointer(_ move: PointerMove) -> Bool {
        guard !server, lane == .primary, !isClosed else { return false }
        return direct?.sendPointer(move.wire) == true
    }
    /// Started once after a validated capability offer. Disconnect wakes the
    /// blocking reader. Never share its queue with video, UI, or stream writes.
    public func readPointers(_ sink: @escaping @Sendable (PointerMove) -> Void) {
        guard server, lane == .primary, let direct, direct.supportsPointer else { return }
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            while self?.isClosed == false {
                guard let data = try? direct.readPointer() else { return }
                if let move = try? PointerMove(wire: data) { sink(move) }
            }
        }
    }
    public var isDirect: Bool { direct != nil }
    public func notifyNetworkChange() { direct?.notifyNetworkChange() }
    public var activePath: TransportSample? { direct?.sample() }
    private let companionConnection: (() throws -> QUICStream)?
    private let lan: LAN?, peer: Fingerprint, server: Bool, audioOnly: Bool, feedbackOnly: Bool
    /// Session traffic is admitted only after TLS pin or full EndpointId validation.
    public var pinnedPeer: Fingerprint { peer }
    private var pacing = false
    // Owned by the stream queue. Each wake admits just the next write.
    private var pacingTimer: DispatchSourceTimer?
    private var pacingStep: (deadline: DispatchTime, resume: () -> Void)?

    private func pace(at deadline: DispatchTime, resume: @escaping () -> Void) {
        guard !isClosed else { return }
        if pacingTimer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in self?.advancePacing() }
            timer.activate()
            pacingTimer = timer
        }
        pacingStep = (deadline, resume)
        pacingTimer?.schedule(deadline: deadline, leeway: .microseconds(100))
    }

    private func advancePacing() {
        guard let step = pacingStep else { return }
        guard DispatchTime.now() >= step.deadline else {
            pacingTimer?.schedule(deadline: step.deadline, leeway: .microseconds(100))
            return
        }
        pacingStep = nil
        if !isClosed { step.resume() }
    }
    public var overlay: Bool { lan?.overlay ?? false }
    public var feedbackReady: Bool { state.withLock { !$0.expectsFeedback || $0.joined } }
    private let queue: DispatchQueue
    private var framer = Framer()
    private let quality = Locked((rtt: 0.0, loss: 0.0))
    public var qualitySample: (rtt: Double, loss: Double) {
        if let activePath { return (activePath.rttMS, activePath.loss) }
        return quality.snapshot
    }
    /// Totals over completed Network.framework reporting intervals only.
    /// Retransmitted transport bytes are a recovery signal, not a packet-loss rate.
    public struct Transfer: Codable, Sendable {
        public private(set) var reports: UInt64 = 0, packets: UInt64 = 0, sent: UInt64 = 0, resent: UInt64 = 0
        fileprivate mutating func add(packets: UInt64, sent: UInt64, resent: UInt64) {
            reports &+= 1
            self.packets &+= packets
            self.sent &+= sent
            self.resent &+= resent
        }
    }
    private let transfer = Locked(Transfer())
    public var measuredTransfer: Transfer { transfer.snapshot }
    private func observePath() {
        guard !isClosed, let connection else { return }
        let pending = connection.startDataTransferReport()
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.isClosed else { return }
            pending.collect(queue: self.queue) { [weak self] report in
                guard let self, !self.isClosed else { return }
                let path = report.aggregatePathReport
                self.transfer.withLock {
                    $0.add(
                        packets: path.sentIPPacketCount, sent: path.sentTransportByteCount,
                        resent: path.retransmittedTransportByteCount)
                }
                let fraction =
                    Double(path.retransmittedTransportByteCount) / Double(max(1, path.sentTransportByteCount))
                self.quality.withLock { $0 = (path.transportSmoothedRTT * 1000, min(1, fraction)) }
                self.observePath()
            }
        }
    }
    private struct State {
        var started = false, ready = false, closed = false, releasing = false
        var revision = WireRevision.legacy
        var audio: QUICLink?, feedback: QUICLink?, clipboard: QUICLink?
        var expectsFeedback = false, joined = false
        var outbound = OutboundMessages()
    }
    private let state = Locked(State())
    public var revision: WireRevision { state.snapshot.revision }
    public var isClosed: Bool { state.snapshot.closed }
    public var pendingBytes: Int { state.withLock { $0.outbound.bytes } }
    public var onReady: (() -> Void)?
    public var onPacket: ((Packet) throws -> Void)?
    public var onClose: ((Fault) -> Void)?
    public var onAudioStream: ((QUICLink) -> Void)?
    private var onFeedbackStream: ((QUICLink) -> Void)?
    fileprivate init(
        connection: QUICStream, lan: LAN, peer: Fingerprint, server: Bool, audioOnly: Bool = false,
        feedbackOnly: Bool = false,
        companionConnection: (() throws -> QUICStream)? = nil
    ) {
        self.direct = nil
        self.lane = audioOnly ? .audio : (feedbackOnly ? .control : .primary)
        self.socket = connection
        self.queue = connection.queue
        self.companionConnection = companionConnection
        self.audioOnly = audioOnly
        self.feedbackOnly = feedbackOnly
        self.framer = Framer(audioOnly: audioOnly, feedbackOnly: feedbackOnly)
        self.lan = lan
        self.peer = peer
        self.server = server
    }
    fileprivate init(direct: any DirectTransport, server: Bool, lane: StreamLane = .primary) {
        self.direct = direct
        self.lane = lane
        self.socket = nil
        self.queue = DispatchQueue(label: "nearview.stream", qos: .userInteractive)
        self.companionConnection = nil
        self.audioOnly = lane == .audio
        self.feedbackOnly = lane == .control
        self.lan = nil
        self.peer = direct.peer
        self.server = server
    }

    public static func client(direct: any DirectTransport, peer: Fingerprint) throws -> QUICLink {
        guard direct.peer == peer else {
            direct.disconnect()
            throw Fault.unauthorized
        }
        return QUICLink(direct: direct, server: false)
    }

    /// One bounded outbox, one writer and one blocking reader per stream.
    /// Never run a blocking read on a queue that also handles sends or Stop.
    private func startDirect(_ transport: any DirectTransport) {
        queue.async { [weak self] in
            guard let self, !isClosed else { return }
            state.withLock {
                // The Rust adapter already authenticated nearview/3. This
                // revision selects the existing accepted/feedback grammar.
                $0.revision = .current
                $0.ready = true
            }
            onReady?()
            let lane = self.lane
            let server = self.server
            let delivery = self.queue
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                do {
                    while self?.isClosed == false {
                        let packet = try autoreleasepool {
                            try lane.parse(transport.read(lane: lane.rawValue), server: server)
                        }
                        try delivery.sync {
                            guard let self, !self.isClosed else { throw Fault.closed }
                            try self.onPacket?(packet)
                        }
                    }
                } catch { self?.close(error as? Fault ?? .transport) }
            }
        }
    }

    public func enableClipboard() throws {
        guard let direct else { return }
        let child = QUICLink(direct: direct, server: server, lane: .clipboard)
        try state.withLock { s in
            guard lane == .primary, !s.closed, s.ready, s.clipboard == nil else { throw Fault.state }
            s.clipboard = child
        }
        child.onPacket = { [weak self] packet in
            guard let self, !isClosed else { throw Fault.closed }
            try onPacket?(packet)
        }
        child.onClose = { [weak self] why in self?.close(why) }
        child.start()
    }

    private func writeDirect(_ transport: any DirectTransport, _ item: OutboundMessages.Item) {
        pacing = true
        writer.async { [weak self] in
            guard let self, !isClosed else { return }
            do {
                try transport.write(
                    lane: lane.rawValue, data: item.packet.encoded, kbps: UInt32(item.budget?.kbps ?? 0))
            } catch {
                close(.transport)
                return
            }
            queue.async { [weak self] in
                guard let self else { return }
                let active = state.withLock { s -> Bool in
                    guard !s.closed else { return false }
                    s.outbound.completed(bytes: item.size)
                    return !s.releasing
                }
                guard active else { return }
                pacing = false
                item.completion?()
                drain()
            }
        }
    }

    public static func client(
        host: String, port: UInt16 = port, identity: DeviceIdentity, peer: Fingerprint,
        revisions: [WireRevision] = WireRevision.allCases
    ) throws
        -> QUICLink
    {
        guard let lan = LAN.route(to: host), port > 0,
            let remote = NWEndpoint.Port(rawValue: port)
        else { throw Fault.bounds }
        let parameters = try TLS.parameters(lan: lan, port: .any, identity: identity, policy: .session(peer, revisions))
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: remote)
        return QUICLink(
            connection: QUICStream(NWConnection(to: endpoint, using: parameters)), lan: lan, peer: peer,
            server: false
        ) {
            let audio = try TLS.parameters(lan: lan, port: .any, identity: identity, policy: .session(peer, [.current]))
            audio.serviceClass = .interactiveVoice
            return QUICStream(NWConnection(to: endpoint, using: audio))
        }
    }

    /// The second stream has a separate serial delivery queue, framer and
    /// bounded outbox. It is never handed to the video or input parser.
    private func child(_ channel: QUICStream?, lane: StreamLane) throws -> QUICLink {
        if let direct { return QUICLink(direct: direct, server: server, lane: lane) }
        guard let channel, let lan else { throw Fault.state }
        return QUICLink(
            connection: channel, lan: lan, peer: peer, server: server,
            audioOnly: lane == .audio, feedbackOnly: lane == .control)
    }
    private func audioStream(_ connection: QUICStream?) throws -> QUICLink {
        let child = try child(connection, lane: .audio)
        let accepted = state.withLock { s in
            guard !audioOnly, !feedbackOnly, s.ready, !s.closed, !s.releasing, s.revision == .current, s.audio == nil
            else {
                return false
            }
            s.audio = child
            return true
        }
        guard accepted else {
            child.close()
            throw Fault.unauthorized
        }
        return child
    }
    public func openAudio() throws -> QUICLink {
        if !server && isDirect { return try audioStream(nil) }
        guard !server, let companionConnection else { throw Fault.transport }
        return try audioStream(companionConnection())
    }
    fileprivate func acceptAudio(_ connection: QUICStream?) {
        guard let child = try? audioStream(connection) else {
            connection?.cancel()
            return
        }
        queue.async { [weak self] in
            guard let self, !self.isClosed, let onAudioStream = self.onAudioStream else {
                child.close()
                return
            }
            onAudioStream(child)
        }
    }
    /// A dedicated, mutually pinned connection carries probe feedback and
    /// controller traffic. The client opens audio only after the join echo,
    /// so the listener never has to infer a role from arrival timing.
    public func enableFeedback(
        session: UInt64, receive: @escaping (Packet) throws -> Void,
        ready: @escaping () -> Void
    ) throws {
        let hello = try Packet(.feedbackJoin, session: session, id: 1)
        try state.withLock { s in
            guard !audioOnly, !feedbackOnly, !s.closed, s.ready, s.revision == .current, !s.expectsFeedback else {
                throw Fault.state
            }
            s.expectsFeedback = true
        }
        let establish: (QUICLink) -> Void = { [weak self] channel in
            guard let self, !self.isClosed else {
                channel.close()
                return
            }
            if !self.server {
                channel.onReady = { [weak channel] in
                    guard channel?.send(hello) == true else {
                        channel?.close()
                        return
                    }
                }
            }
            channel.onPacket = { [weak self, weak channel] packet in
                guard let self, let channel, !self.isClosed, packet.session == session else { throw Fault.stale }
                if !self.feedbackReady {
                    guard packet == hello else { throw Fault.unauthorized }
                    if self.server && !channel.send(hello) { throw Fault.transport }
                    self.state.withLock { $0.joined = true }
                    ready()
                    return
                }
                guard packet.kind.usesFeedback else { throw Fault.unauthorized }
                try receive(packet)
            }
            channel.onClose = { [weak self] why in self?.close(why) }
            channel.start()
        }
        if isDirect {
            establish(try feedbackStream(nil))
        } else if server {
            onFeedbackStream = establish
        } else {
            guard let connection = try companionConnection?() else { throw Fault.transport }
            establish(try feedbackStream(connection))
        }
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, !self.feedbackReady else { return }
            self.close(.timeout)
        }
    }
    private func feedbackStream(_ connection: QUICStream?) throws -> QUICLink {
        let child = try child(connection, lane: .control)
        try state.withLock { s in
            guard s.expectsFeedback, !s.closed, !s.releasing, s.feedback == nil else { throw Fault.unauthorized }
            s.feedback = child
        }
        return child
    }
    fileprivate func acceptFeedback(_ connection: QUICStream) {
        queue.async { [weak self] in
            guard let self, let establish = self.onFeedbackStream, let child = try? self.feedbackStream(connection)
            else {
                connection.cancel()
                return
            }
            establish(child)
        }
    }
    public func start() {
        guard
            state.withLock({ s in
                if s.started || s.closed { return false }
                s.started = true
                return true
            })
        else { return }
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, !self.state.snapshot.ready else { return }
            self.terminate(.timeout)
        }
        if let direct {
            startDirect(direct)
            return
        }
        guard let socket, let connection, let lan else {
            close(.transport)
            return
        }
        socket.observe(state: { [weak self, weak connection] status in
            guard let self, let connection, !self.isClosed else { return }
            switch status {
            case .ready:
                guard let path = connection.currentPath, lan.safe(path, peer: connection.endpoint),
                    TLS.verified(connection, pin: peer),
                    let metadata = connection.metadata(definition: NWProtocolQUIC.definition)
                        as? NWProtocolQUIC.Metadata,
                    let alpn = metadata.negotiatedALPN, let revision = WireRevision(rawValue: alpn),
                    !(audioOnly || feedbackOnly) || revision == .current,
                    metadata.streamIdentifier == 0
                else {
                    terminate(.unauthorized)
                    return
                }
                // Stationary capture and silence both stop sending media.
                // A probe on another connection cannot keep them alive.
                if !server && !feedbackOnly { metadata.keepAlive = .seconds(2) }
                state.withLock {
                    $0.revision = revision
                    $0.ready = true
                }
                onReady?()
                receive()
                if server && !audioOnly && !feedbackOnly { observePath() }
            case .failed, .waiting:
                // A denied Local Network path needs owner consent, never a fallback route.
                let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                terminate(denied ? .localNetworkDenied : .transport)
            case .cancelled: terminate(.transport)
            default: break
            }
        }, path: { [weak self, weak connection] path in
            guard let self, let connection, self.state.snapshot.ready else { return }
            if !lan.safe(path, peer: connection.endpoint) { self.close(.transport) }
        }, viability: { [weak self] viable in
            if !viable && self?.state.snapshot.ready == true { self?.close(.transport) }
        })
    }
    // A cancelled transport can lose the suffix of a paced picture. Discard
    // the entire framer on either kind of termination. Only an orderly FIN
    // asserts that the peer has finished sending complete messages.
    static func receiveEnd(_ framer: SharedProtocol.Framer, final: Bool, failed: Bool) throws -> Fault? {
        if failed { return .transport }
        guard final else { return nil }
        try framer.finish()
        return .closed
    }
    private func receive() {
        guard !isClosed, let connection else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, last, error in
            guard let self, !self.isClosed else { return }
            do {
                if let data {
                    for p in try self.framer.push(data) {
                        guard !self.isClosed, self.server ? p.kind.fromClient : p.kind.fromHost else {
                            throw Fault.unauthorized
                        }
                        if p.kind.usesFeedback && self.state.snapshot.expectsFeedback { throw Fault.unauthorized }
                        try self.onPacket?(p)
                    }
                }
                // Parse received bytes first. A complete, invalid header or
                // payload remains terminal even when an error accompanies it.
                if let reason = try Self.receiveEnd(self.framer, final: last, failed: error != nil) {
                    self.terminate(reason)
                    return
                }
                self.receive()
            } catch { self.terminate(error as? Fault ?? .malformed) }
        }
    }
    @discardableResult
    public func send(_ packet: Packet, budget: WANBudget? = nil, completion: (() -> Void)? = nil) -> Bool {
        if isDirect && lane == .primary && StreamLane(packet.kind) == .clipboard {
            guard let child = state.withLock({ s in !s.closed && !s.releasing ? s.clipboard : nil }) else {
                return false
            }
            return child.send(packet, completion: completion)
        }
        if packet.kind.usesFeedback, let route = state.withLock({ s -> State? in s.expectsFeedback ? s : nil }) {
            guard !route.closed, !route.releasing, route.joined, let child = route.feedback else { return false }
            return child.send(packet, completion: completion)
        }
        if isDirect && StreamLane(packet.kind) != lane { return false }
        if feedbackOnly && !packet.kind.usesFeedback && packet.kind != .feedbackJoin { return false }
        if !feedbackOnly && packet.kind == .feedbackJoin { return false }
        if budget != nil && packet.kind != .picture && packet.kind != .timedPicture { return false }
        guard (packet.kind == .opus || packet.kind == .audioJoin) == audioOnly,
            server ? packet.kind.fromHost : packet.kind.fromClient
        else { return false }
        let admission = state.withLock { s -> OutboundMessages.Admission? in
            guard s.ready, !s.closed, !s.releasing else { return nil }
            if (audioOnly || lane == .clipboard) && s.outbound.count >= 4 { return nil }
            return s.outbound.enqueue(packet, budget: budget, completion: completion)
        }
        switch admission {
        case .schedule: queue.async { [weak self] in self?.drain() }
        case .queued, .merged: break
        case .full:
            close(.capacity)
            return false
        case nil: return false
        }
        return true
    }
    private func drain() {
        guard !pacing else { return }
        while let item = state.withLock({ s -> OutboundMessages.Item? in
            guard !s.closed, !s.releasing else { return nil }
            return s.outbound.next()
        }) {
            if let direct {
                writeDirect(direct, item)
                return
            }
            guard let connection else {
                close(.transport)
                return
            }
            if let budget = item.budget, item.size > budget.quantum {
                pacing = true
                writeVideo(item.packet.encoded, offset: 0, budget: budget, completion: item.completion)
                return
            }
            let bytes = item.size
            let completion = item.completion
            connection.send(
                content: item.packet.encoded,
                completion: .contentProcessed { [weak self] error in
                    guard let self else { return }
                    let active = self.state.withLock { s -> Bool in
                        guard !s.closed else { return false }
                        s.outbound.completed(bytes: bytes)
                        return !s.releasing
                    }
                    guard active else { return }
                    if error != nil { self.terminate(.transport) } else { completion?() }
                })
        }
    }
    /// One write at a time. Neither a timer nor contentProcessed can accumulate
    /// a batch of future sends. Cancelling a session discards the unsent suffix.
    private func writeVideo(_ data: Data, offset: Int, budget: WANBudget, completion: (() -> Void)?) {
        guard !isClosed, let connection else { return }
        let end = min(data.count, offset + budget.quantum)
        let deadline = DispatchTime.now() + .nanoseconds(Int(budget.durationNS(bytes: end - offset)))
        connection.send(
            content: data.subdata(in: offset..<end),
            completion: .contentProcessed { [weak self] error in
                guard let self, !self.isClosed else { return }
                if error != nil {
                    self.terminate(.transport)
                    return
                }
                if end < data.count {
                    self.pace(at: deadline) { [weak self] in
                        self?.writeVideo(data, offset: end, budget: budget, completion: completion)
                    }
                } else {
                    self.state.withLock { s in
                        if !s.closed { s.outbound.completed(bytes: data.count) }
                    }
                    self.pacing = false
                    completion?()
                    self.drain()
                }
            })
    }
    /// Best effort before background suspension. The host also revokes on link loss or lease expiry.
    public func releaseAndClose(_ packet: Packet) {
        guard !server, packet.kind == .release,
            state.withLock({ s in
                guard s.ready, !s.closed, !s.releasing else { return false }
                s.releasing = true
                s.outbound.discardWaiting()
                return true
            })
        else {
            close()
            return
        }
        if let child = state.snapshot.feedback {
            child.releaseAndClose(packet)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { [self] in close() }
            return
        }
        let data = packet.encoded
        if let direct {
            writer.async { [self] in
                guard !isClosed else { return }
                try? direct.write(lane: lane.rawValue, data: data, kbps: 0)
                try? direct.finish(lane: lane.rawValue)
                close()
            }
        } else if let connection {
            queue.async { [self] in
                guard !isClosed else { return }
                connection.send(
                    content: data, contentContext: .finalMessage, isComplete: true,
                    completion: .contentProcessed { [self] _ in close() })
            }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.08) { [self] in close() }
    }
    public func close(_ reason: Fault = .closed) {
        let first = state.withLock { s -> Bool in
            if s.closed { return false }
            s.closed = true
            s.ready = false
            s.outbound = OutboundMessages()
            return true
        }
        guard first else { return }
        if lane == .primary { direct?.disconnect() }
        state.snapshot.clipboard?.close()
        state.snapshot.feedback?.close()
        state.snapshot.audio?.close()
        // cancel() can emit a clean FIN after only the first quantum of a
        // paced picture. A timed-out publisher abandons its unsent suffix.
        // Reset that stream, preserving FIN for actual orderly closes.
        if server && (reason == .timeout || reason == .transport) {
            connection?.forceCancel()
        } else {
            connection?.cancel()
        }
        queue.async { [self] in
            pacingStep = nil
            pacingTimer?.cancel()
            pacingTimer = nil
            framer = Framer()
            let callback = onClose
            onReady = nil
            onAudioStream = nil
            onFeedbackStream = nil
            onClose = nil
            onPacket = nil
            callback?(reason)
        }
    }
    private func terminate(_ reason: Fault) { close(reason) }
    deinit {
        if lane == .primary { direct?.disconnect() }
        connection?.cancel()
    }
}

public final class QUICHost: @unchecked Sendable {
    private let listener: NWListener?
    private let direct: (any DirectListener)?
    public var isDirect: Bool { direct != nil }
    private let queue = DispatchQueue(label: "nearview.listener", qos: .userInteractive)
    public let lan: LAN?
    private let access: HostAccess
    #if os(macOS)
    private var legacyDiscovery: LegacyDiscovery?
    #endif
    private var handshakes = [(group: NWConnectionGroup, stream: QUICStream?)]()
    private let stopped = Locked(false)
    private let active = Locked<QUICLink?>(nil)
    private let admitted = Locked<NWConnectionGroup?>(nil)
    private let companion = Locked<NWConnectionGroup?>(nil)
    private let allowAudio = Locked(false)
    private let controlGroup = Locked<NWConnectionGroup?>(nil)
    private let allowFeedback = Locked(false)
    public func enableFeedback(for link: QUICLink) {
        queue.async { [weak self, weak link] in
            guard let self, let link, active.snapshot === link, !link.isClosed, !stopped.snapshot else { return }
            allowFeedback.withLock { $0 = true }
        }
    }
    /// A second, independently flow-controlled QUIC connection to the same
    /// listener is admitted only after an audio-capable authenticated hello.
    public func enableAudio(for link: QUICLink) {
        queue.async { [weak self, weak link] in
            guard let self, let link, active.snapshot === link, !link.isClosed, !stopped.snapshot else { return }
            if link.isDirect {
                link.acceptAudio(nil)
                return
            }
            allowAudio.withLock { $0 = true }
        }
    }
    public var onReady: ((UInt16) -> Void)?
    public var onAccept: ((QUICLink) -> Void)?
    public var onFailure: ((Fault) -> Void)?
    public init(
        lan: LAN, port: UInt16 = QUICLink.port, identity: DeviceIdentity, peer: Fingerprint, advertise: Bool = false,
        revisions: [WireRevision] = WireRevision.allCases
    ) throws {
        self.direct = nil
        self.lan = lan
        self.access = HostAccess(peer)
        guard port != 0 || lan.loopback, let local = NWEndpoint.Port(rawValue: port) else { throw Fault.bounds }
        let params = try TLS.parameters(lan: lan, port: local, identity: identity, policy: .hosting(access, revisions))
        // TLS.parameters already binds both the LAN address and port.
        // Supplying a second nonzero port to NWListener fails with EINVAL.
        listener = try NWListener(using: params)
        if let service = try Discovery.service(on: lan, port: port, enabled: advertise) { listener?.service = service }
    }
    public init(direct: any DirectListener) {
        self.direct = direct
        self.access = HostAccess(direct.peer)
        self.listener = nil
        self.lan = nil
    }
    public func setViewers(_ viewers: [HostViewer]) throws {
        guard !stopped.snapshot else { throw Fault.closed }
        let selected = viewers.filter { $0.direct == isDirect }
        let pins = selected.map(\.pin)
        // Deny removals immediately, before extending the Rust allowlist.
        access.peers.withLock { $0.removeAll { !pins.contains($0) } }
        try direct?.setViewers(selected.compactMap(\.target))
        access.peers.withLock { $0 = pins }
    }
    public func permits(_ pin: Fingerprint) -> Bool { !stopped.snapshot && access.permits(pin) }
    public func liveEnrollment() throws -> any PairingEndpoint {
        guard let direct, !stopped.snapshot else { throw Fault.closed }
        return try direct.liveEnrollment()
    }
    @MainActor func register(_ invitation: InvitationExchange, on route: LAN) throws {
        guard route == lan, !stopped.snapshot else { throw Fault.unauthorized }
        try access.invitation.withLock { current in
            guard current == nil else { throw Fault.state }
            current = invitation
        }
    }
    func unregister(_ invitation: InvitationExchange) {
        access.invitation.withLock { if $0 === invitation { $0 = nil } }
    }
    private func acceptNext(_ direct: any DirectListener) {
        guard !stopped.snapshot else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let channel = try direct.accept()
                guard let self, !self.stopped.snapshot else {
                    channel.disconnect()
                    return
                }
                self.queue.async { [weak self] in
                    guard let self, !self.stopped.snapshot, self.active.snapshot == nil else {
                        channel.disconnect()
                        return
                    }
                    guard self.permits(channel.peer) else {
                        channel.disconnect()
                        self.acceptNext(direct)
                        return
                    }
                    let link = QUICLink(direct: channel, server: true)
                    self.active.withLock { $0 = link }
                    guard !self.stopped.snapshot else {
                        link.close()
                        return
                    }
                    self.onAccept?(link)
                }
            } catch {
                guard let self, !self.stopped.snapshot else { return }
                self.onFailure?(.transport)
            }
        }
    }
    public func start() {
        if let direct {
            onReady?(49515)
            acceptNext(direct)
            return
        }
        guard let listener, let lan else {
            onFailure?(.transport)
            return
        }
        listener.stateUpdateHandler = { [weak self, weak listener] status in
            guard let self, let listener, !self.stopped.snapshot else { return }
            switch status {
            case .ready:
                guard let port = listener.port else {
                    onFailure?(.transport)
                    return
                }
                #if os(macOS)
                if listener.service != nil, legacyDiscovery == nil {
                    legacyDiscovery = LegacyDiscovery(on: lan, port: port.rawValue)
                }
                #endif
                onReady?(port.rawValue)
            case .waiting:
                #if os(macOS)
                legacyDiscovery = nil
                #endif
                break  // NWListener can become ready again on its original interface.
            case .failed:
                onFailure?(.transport)
                stop()
            default: break
            }
        }
        listener.newConnectionGroupHandler = { [weak self] group in
            guard let self, !self.stopped.snapshot, self.handshakes.count < 8 else {
                group.cancel()
                return
            }
            self.handshakes.append((group, nil))
            group.stateUpdateHandler = { [weak self, weak group] state in
                guard let self, let group else { return }
                switch state {
                case .cancelled, .failed:
                    if let index = self.handshakes.firstIndex(where: { $0.group === group }) {
                        self.handshakes.remove(at: index).stream?.cancel()
                    }
                    guard self.admitted.snapshot === group else { return }
                    if let link = self.active.snapshot { link.close(.transport) } else { self.releaseGroups() }
                default: break
                }
            }
            group.newConnectionHandler = { [weak self, weak group] connection in
                guard let self, let group, !self.stopped.snapshot,
                      let index = self.handshakes.firstIndex(where: { $0.group === group }),
                      self.handshakes[index].stream == nil else {
                    connection.cancel()
                    return
                }
                let stream = QUICStream(connection)
                self.handshakes[index].stream = stream
                stream.observe(state: { [weak self, weak group] status in
                    guard let self, let group else { return }
                    switch status {
                    case .ready:
                        self.queue.async { [weak self] in self?.admitIfReady(group, on: lan) }
                    case .cancelled, .failed, .waiting: group.cancel()
                    default: break
                    }
                }, path: { [weak connection] path in
                    guard let connection, case .ready = connection.state else { return }
                    if !lan.safe(path, peer: connection.endpoint) { connection.cancel() }
                }, viability: { [weak connection] viable in
                    if !viable, case .ready = connection?.state { connection?.cancel() }
                })
            }
            group.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 6) { [weak self, weak group] in
                guard let self, let group, let index = self.handshakes.firstIndex(where: { $0.group === group }) else { return }
                self.handshakes.remove(at: index).stream?.cancel()
                group.cancel()
            }
        }
        listener.start(queue: queue)
    }

    /// Never infer a peer from its address, list order or arrival time.
    private func admitIfReady(_ group: NWConnectionGroup, on lan: LAN) {
        guard !stopped.snapshot, let index = handshakes.firstIndex(where: { $0.group === group }),
              let stream = handshakes[index].stream else { return }
        handshakes.remove(at: index)
        let connection = stream.connection
        func reject() { connection.cancel(); group.cancel() }
        guard case .ready = connection.state, let path = connection.currentPath,
              lan.safe(path, peer: connection.endpoint),
              let meta = connection.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
              meta.streamIdentifier == 0, let name = meta.negotiatedALPN,
              let pin = TLS.fingerprint(meta) else { return reject() }
        if TLS.enrollmentProtocols.contains(name) {
            guard let receiver = access.invitation.snapshot else { return reject() }
            DispatchQueue.main.async { [weak self, weak receiver] in
                guard let self, let receiver, !self.stopped.snapshot, self.access.invitation.snapshot === receiver
                else { connection.cancel(); group.cancel(); return }
                receiver.admitLive(group, stream)
            }
            return
        }
        guard TLS.alpn.contains(name), permits(pin) else { return reject() }
        if let main = active.snapshot {
            guard !main.isClosed, main.pinnedPeer == pin else { return reject() }
            if allowFeedback.snapshot && controlGroup.snapshot == nil {
                controlGroup.withLock { $0 = group }
                main.acceptFeedback(stream)
            } else if allowAudio.snapshot && companion.snapshot == nil {
                companion.withLock { $0 = group }
                main.acceptAudio(stream)
            } else { reject() }
            return
        }
        guard admitted.snapshot == nil else { return reject() }
        let link = QUICLink(connection: stream, lan: lan, peer: pin, server: true)
        admitted.withLock { $0 = group }
        active.withLock { $0 = link }
        guard permits(pin) else { releaseGroups(); return }
        onAccept?(link)
    }
    /// Only the listener queue can replace one generation of stream groups
    /// with the next. Keep the original bound socket and Bonjour registration.
    public func retire(_ link: QUICLink, completion: @escaping () -> Void) {
        queue.async { [weak self] in
            guard let self, !stopped.snapshot, active.snapshot === link else { return }
            releaseGroups()
            completion()
            if let direct { acceptNext(direct) }
        }
    }
    private func releaseGroups() {
        allowFeedback.withLock { $0 = false }
        allowAudio.withLock { $0 = false }
        let old = active.withLock { current in
            defer { current = nil }
            return current
        }
        for slot in [controlGroup, companion, admitted] {
            let group = slot.withLock { current in
                defer { current = nil }
                return current
            }
            group?.cancel()
        }
        old?.close()
    }
    /// Close admission immediately. On an explicit Stop allow a short flush
    /// of the authenticated terminal indication, with no media or consent.
    public func stop(final: Packet? = nil) {
        guard
            stopped.withLock({ flag in
                if flag { return false }
                flag = true
                return true
            })
        else { return }
        listener?.cancel()
        if let invitation = access.invitation.withLock({ value in
            defer { value = nil }
            return value
        }) {
            DispatchQueue.main.async { invitation.cancel() }
        }
        queue.async { [weak self] in
            guard let self else { return }
            #if os(macOS)
            legacyDiscovery = nil
            #endif
            handshakes.forEach {
                $0.stream?.cancel()
                $0.group.cancel()
            }
            handshakes.removeAll()
        }
        direct?.stopAdmission()
        if let final, final.kind == .endSharing, let link = active.snapshot, link.send(final) {
            queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [self] in releaseGroups() }
            if let direct {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(310)) {
                    direct.shutdown()
                }
            }
        } else {
            releaseGroups()
            if let direct { DispatchQueue.global(qos: .userInitiated).async { direct.shutdown() } }
        }
    }
    deinit { stop() }
}
