import Foundation
import Network
import Security
import SharedProtocol

enum TLS {
    static let enrollmentALPN = "nearview/pair/1"
    enum Policy {
        case session(Fingerprint, [WireRevision])
        case joining(Fingerprint)
        case inviting
        var protocols: [String] {
            switch self {
            case .session(_, let revisions): return revisions.map(\.rawValue)
            case .joining, .inviting: return [TLS.enrollmentALPN]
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
        quic.idleTimeout = policy.protocols == [enrollmentALPN] ? 120000 : 6000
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
            { _, request, finish in
                let trust = sec_trust_copy_ref(request).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first
                else {
                    finish(false)
                    return
                }
                switch policy {
                case .session(let peer, _), .joining(let peer): finish(peer.matches(leaf))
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

public final class QUICLink: @unchecked Sendable {
    public static let port: UInt16 = 49514
    private let connection: NWConnection?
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
    private let companionConnection: (() throws -> NWConnection)?
    private let lan: LAN?, peer: Fingerprint, server: Bool, audioOnly: Bool, feedbackOnly: Bool
    /// Session traffic is admitted only after TLS pin or full EndpointId validation.
    public var pinnedPeer: Fingerprint { peer }
    private var pacing = false
    public var overlay: Bool { lan?.overlay ?? false }
    public var feedbackReady: Bool { state.withLock { !$0.expectsFeedback || $0.joined } }
    private let queue = DispatchQueue(label: "nearview.stream", qos: .userInteractive)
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
        connection: NWConnection, lan: LAN, peer: Fingerprint, server: Bool, audioOnly: Bool = false,
        feedbackOnly: Bool = false,
        companionConnection: (() throws -> NWConnection)? = nil
    ) {
        self.direct = nil
        self.lane = audioOnly ? .audio : (feedbackOnly ? .control : .primary)
        self.connection = connection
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
        self.connection = nil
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
            connection: NWConnection(to: endpoint, using: parameters), lan: lan, peer: peer,
            server: false
        ) {
            let audio = try TLS.parameters(lan: lan, port: .any, identity: identity, policy: .session(peer, [.current]))
            audio.serviceClass = .interactiveVoice
            return NWConnection(to: endpoint, using: audio)
        }
    }

    /// The second stream has a separate serial delivery queue, framer and
    /// bounded outbox. It is never handed to the video or input parser.
    private func child(_ channel: NWConnection?, lane: StreamLane) throws -> QUICLink {
        if let direct { return QUICLink(direct: direct, server: server, lane: lane) }
        guard let channel, let lan else { throw Fault.state }
        return QUICLink(
            connection: channel, lan: lan, peer: peer, server: server,
            audioOnly: lane == .audio, feedbackOnly: lane == .control)
    }
    private func audioStream(_ connection: NWConnection?) throws -> QUICLink {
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
    fileprivate func acceptAudio(_ connection: NWConnection?) {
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
    private func feedbackStream(_ connection: NWConnection?) throws -> QUICLink {
        let child = try child(connection, lane: .control)
        try state.withLock { s in
            guard s.expectsFeedback, !s.closed, !s.releasing, s.feedback == nil else { throw Fault.unauthorized }
            s.feedback = child
        }
        return child
    }
    fileprivate func acceptFeedback(_ connection: NWConnection) {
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
        guard let connection, let lan else {
            close(.transport)
            return
        }
        connection.stateUpdateHandler = { [weak self, weak connection] status in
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
        }
        connection.pathUpdateHandler = { [weak self, weak connection] path in
            guard let self, let connection, self.state.snapshot.ready else { return }
            if !lan.safe(path, peer: connection.endpoint) { self.close(.transport) }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            if !viable && self?.state.snapshot.ready == true { self?.close(.transport) }
        }
        connection.start(queue: queue)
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
                    self.queue.asyncAfter(deadline: deadline) { [weak self] in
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
    private let lan: LAN?, peer: Fingerprint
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
        self.peer = peer
        guard port != 0 || lan.loopback, let local = NWEndpoint.Port(rawValue: port) else { throw Fault.bounds }
        let params = try TLS.parameters(lan: lan, port: local, identity: identity, policy: .session(peer, revisions))
        // TLS.parameters already binds both the LAN address and port.
        // Supplying a second nonzero port to NWListener fails with EINVAL.
        listener = try NWListener(using: params)
        if let service = try Discovery.service(on: lan, port: port, enabled: advertise) { listener?.service = service }
    }
    public init(direct: any DirectListener) {
        self.direct = direct
        self.peer = direct.peer
        self.listener = nil
        self.lan = nil
    }
    private func acceptNext(_ direct: any DirectListener) {
        guard !stopped.snapshot else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let channel = try direct.accept()
                guard let self, !self.stopped.snapshot, channel.peer == self.peer else {
                    channel.disconnect()
                    return
                }
                self.queue.async { [weak self] in
                    guard let self, !self.stopped.snapshot, self.active.snapshot == nil else {
                        channel.disconnect()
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
            case .ready: if let port = listener.port { onReady?(port.rawValue) } else { onFailure?(.transport) }
            case .waiting: break  // NWListener can become ready again on its original interface.
            case .failed:
                onFailure?(.transport)
                stop()
            default: break
            }
        }
        listener.newConnectionGroupHandler = { [weak self] group in
            guard let self, !self.stopped.snapshot else {
                group.cancel()
                return
            }
            let first = self.admitted.withLock { existing in
                guard existing == nil else { return false }
                existing = group
                return true
            }
            if !first && self.allowFeedback.snapshot
                && self.controlGroup.withLock({ groupSlot in
                    guard groupSlot == nil else { return false }
                    groupSlot = group
                    return true
                })
            {
                guard let main = self.active.snapshot, !main.isClosed, !self.stopped.snapshot else {
                    group.cancel()
                    return
                }
                group.newConnectionHandler = { [weak self, weak main] connection in
                    guard let self, let main, self.active.snapshot === main, !main.isClosed, !self.stopped.snapshot,
                        lan.accepts(connection.endpoint)
                    else {
                        connection.cancel()
                        return
                    }
                    main.acceptFeedback(connection)
                }
                group.start(queue: self.queue)
                return
            }
            if !first {
                guard self.allowAudio.snapshot, let main = self.active.snapshot, !main.isClosed,
                    self.companion.withLock({ audio in
                        guard audio == nil else { return false }
                        audio = group
                        return true
                    }), !self.stopped.snapshot
                else {
                    group.cancel()
                    return
                }
                group.newConnectionHandler = { [weak self, weak main] connection in
                    guard let self, let main, self.active.snapshot === main, !main.isClosed, !self.stopped.snapshot,
                        lan.accepts(connection.endpoint)
                    else {
                        connection.cancel()
                        return
                    }
                    main.acceptAudio(connection)
                }
                group.start(queue: self.queue)
                return
            }
            guard !self.stopped.snapshot else {
                group.cancel()
                return
            }
            group.stateUpdateHandler = { [weak self, weak group] state in
                guard let self, let group else { return }
                switch state {
                case .cancelled, .failed:
                    // Late cancellation of a retired group must never close its successor.
                    guard self.admitted.snapshot === group else { return }
                    if let link = self.active.snapshot { link.close(.transport) } else { self.releaseGroups() }
                default: break
                }
            }
            group.newConnectionHandler = { [weak self, weak group] connection in
                guard let self, let group, self.admitted.snapshot === group, !self.stopped.snapshot,
                    lan.accepts(connection.endpoint)
                else {
                    connection.cancel()
                    return
                }
                let link = QUICLink(connection: connection, lan: lan, peer: self.peer, server: true)
                let accepted = self.active.withLock { current in
                    guard current == nil else { return false }
                    current = link
                    return true
                }
                guard accepted, !self.stopped.snapshot else {
                    link.close()
                    return
                }
                self.onAccept?(link)
            }
            group.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 6) { [weak self, weak group] in
                guard let self, let group, self.admitted.snapshot === group, self.active.snapshot == nil else { return }
                self.releaseGroups()
            }
        }
        listener.start(queue: queue)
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
