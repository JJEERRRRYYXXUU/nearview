import Foundation
import Network
import Security
import SharedProtocol

private enum TLS {
    static let alpn = "nearview/1"
    static let queue = DispatchQueue(label: "nearview.trust", qos: .userInitiated)
    static func parameters(lan: LAN, port: NWEndpoint.Port, identity: DeviceIdentity, peer: Fingerprint) throws
        -> NWParameters
    {
        let quic = NWProtocolQUIC.Options(alpn: [alpn])
        quic.direction = .bidirectional
        quic.initialMaxStreamsBidirectional = 1
        quic.initialMaxStreamsUnidirectional = 0
        quic.initialMaxData = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalRemote = 8 * 1024 * 1024
        quic.initialMaxStreamDataBidirectionalLocal = 8 * 1024 * 1024
        quic.idleTimeout = 6000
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
                finish(peer.matches(leaf))
            }, queue)
        let p = NWParameters(quic: quic)
        p.prohibitedInterfaceTypes = [.cellular, .other]
        if lan.loopback { p.requiredInterfaceType = .loopback }
        #if os(iOS)
        if !lan.loopback { p.requiredInterfaceType = .wifi }
        #endif
        guard let local = IPv4Address(lan.address) else { throw Fault.bounds }
        p.requiredLocalEndpoint = .hostPort(host: .ipv4(local), port: port)
        p.includePeerToPeer = false
        p.serviceClass = .interactiveVideo
        return p
    }
    static func verified(_ link: NWConnection, pin: Fingerprint) -> Bool {
        guard let meta = link.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
            meta.negotiatedALPN == alpn
        else { return false }
        let state = Locked<Fingerprint?>(nil)
        let available = sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) {
            certificate in
            state.withLock { first in
                if first == nil {
                    first = Fingerprint(certificate: sec_certificate_copy_ref(certificate).takeRetainedValue())
                }
            }
        }
        return available && state.snapshot == pin
    }
}

public final class QUICLink: @unchecked Sendable {
    public static let port: UInt16 = 49514
    private let connection: NWConnection, lan: LAN, peer: Fingerprint, server: Bool
    private let queue = DispatchQueue(label: "nearview.stream", qos: .userInteractive)
    private var framer = Framer()
    private let quality = Locked((rtt: 0.0, loss: 0.0))
    public var qualitySample: (rtt: Double, loss: Double) { quality.snapshot }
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
        guard !isClosed else { return }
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
        var outbound = OutboundMessages()
    }
    private let state = Locked(State())
    public var isClosed: Bool { state.snapshot.closed }
    public var pendingBytes: Int { state.withLock { $0.outbound.bytes } }
    public var onReady: (() -> Void)?
    public var onPacket: ((Packet) throws -> Void)?
    public var onClose: ((Fault) -> Void)?
    fileprivate init(connection: NWConnection, lan: LAN, peer: Fingerprint, server: Bool) {
        self.connection = connection
        self.lan = lan
        self.peer = peer
        self.server = server
    }
    public static func client(host: String, port: UInt16 = port, identity: DeviceIdentity, peer: Fingerprint) throws
        -> QUICLink
    {
        guard let lan = LAN.route(to: host), let address = IPv4Address(host), port > 0,
            let remote = NWEndpoint.Port(rawValue: port)
        else { throw Fault.bounds }
        let parameters = try TLS.parameters(lan: lan, port: .any, identity: identity, peer: peer)
        return QUICLink(
            connection: NWConnection(host: .ipv4(address), port: remote, using: parameters), lan: lan, peer: peer,
            server: false)
    }
    public func start() {
        guard
            state.withLock({ s in
                if s.started || s.closed { return false }
                s.started = true
                return true
            })
        else { return }
        connection.stateUpdateHandler = { [weak self] status in
            guard let self, !self.isClosed else { return }
            switch status {
            case .ready:
                guard let path = connection.currentPath, lan.safe(path, peer: connection.endpoint),
                    TLS.verified(connection, pin: peer)
                else {
                    terminate(.unauthorized)
                    return
                }
                state.withLock { $0.ready = true }
                onReady?()
                receive()
                if server { observePath() }
            case .failed, .waiting:
                // A denied Local Network path needs owner consent, never a fallback route.
                let denied = connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                terminate(denied ? .localNetworkDenied : .transport)
            case .cancelled: terminate(.transport)
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self] path in
            guard let self, self.state.snapshot.ready else { return }
            if !self.lan.safe(path, peer: self.connection.endpoint) { self.close(.transport) }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            if !viable && self?.state.snapshot.ready == true { self?.close(.transport) }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, !self.state.snapshot.ready else { return }
            self.terminate(.timeout)
        }
    }
    private func receive() {
        guard !isClosed else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, last, error in
            guard let self, !self.isClosed else { return }
            do {
                if let data {
                    for p in try self.framer.push(data) {
                        guard !self.isClosed, self.server ? p.kind.fromClient : p.kind.fromHost else {
                            throw Fault.unauthorized
                        }
                        try self.onPacket?(p)
                    }
                }
                if last || error != nil {
                    try self.framer.finish()
                    self.terminate(.closed)
                    return
                }
                self.receive()
            } catch { self.terminate(error as? Fault ?? .malformed) }
        }
    }
    @discardableResult
    public func send(_ packet: Packet, completion: (() -> Void)? = nil) -> Bool {
        guard server ? packet.kind.fromHost : packet.kind.fromClient else { return false }
        let admission = state.withLock { s -> OutboundMessages.Admission? in
            guard s.ready, !s.closed, !s.releasing else { return nil }
            return s.outbound.enqueue(packet, completion: completion)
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
        while let item = state.withLock({ s -> OutboundMessages.Item? in
            guard !s.closed, !s.releasing else { return nil }
            return s.outbound.next()
        }) {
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
        let data = packet.encoded
        queue.async { [self] in
            guard !isClosed else { return }
            connection.send(
                content: data, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { [self] _ in close() })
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
        connection.cancel()
        queue.async { [self] in
            framer = Framer()
            let callback = onClose
            onReady = nil
            onClose = nil
            onPacket = nil
            callback?(reason)
        }
    }
    private func terminate(_ reason: Fault) { close(reason) }
    deinit { connection.cancel() }
}

public final class QUICHost: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "nearview.listener", qos: .userInteractive)
    private let lan: LAN, peer: Fingerprint
    private let stopped = Locked(false)
    private let active = Locked<QUICLink?>(nil)
    private let admitted = Locked<NWConnectionGroup?>(nil)
    public var onReady: ((UInt16) -> Void)?
    public var onAccept: ((QUICLink) -> Void)?
    public var onFailure: ((Fault) -> Void)?
    public init(
        lan: LAN, port: UInt16 = QUICLink.port, identity: DeviceIdentity, peer: Fingerprint, advertise: Bool = false
    ) throws {
        self.lan = lan
        self.peer = peer
        guard port != 0 || lan.loopback, let local = NWEndpoint.Port(rawValue: port) else { throw Fault.bounds }
        let params = try TLS.parameters(lan: lan, port: local, identity: identity, peer: peer)
        // TLS.parameters already binds both the LAN address and port.
        // Supplying a second nonzero port to NWListener fails with EINVAL.
        listener = try NWListener(using: params)
        if let service = try Discovery.service(on: lan, port: port, enabled: advertise) { listener.service = service }
    }
    public func start() {
        listener.stateUpdateHandler = { [weak self] status in
            guard let self, !self.stopped.snapshot else { return }
            switch status {
            case .ready: if let port = listener.port { onReady?(port.rawValue) } else { onFailure?(.transport) }
            case .failed, .waiting:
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
            guard first, !self.stopped.snapshot else {
                group.cancel()
                return
            }
            group.stateUpdateHandler = { [weak self, weak group] state in
                guard let self, let group else { return }
                switch state {
                case .cancelled, .failed:
                    self.admitted.withLock { g in if g === group { g = nil } }
                    self.active.snapshot?.close()
                default: break
                }
            }
            group.newConnectionHandler = { [weak self, weak group] connection in
                guard let self, let group, self.admitted.snapshot === group, !self.stopped.snapshot,
                    self.lan.accepts(connection.endpoint)
                else {
                    connection.cancel()
                    return
                }
                let link = QUICLink(connection: connection, lan: self.lan, peer: self.peer, server: true)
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
        }
        listener.start(queue: queue)
    }
    public func stop() {
        stopped.withLock { $0 = true }
        listener.cancel()
        admitted.snapshot?.cancel()
        let link = active.withLock { s -> QUICLink? in
            defer { s = nil }
            return s
        }
        link?.close()
    }
    deinit { stop() }
}
