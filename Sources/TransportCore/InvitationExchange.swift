import Foundation
import Network
import SharedProtocol

/// A short-lived, single-purpose mTLS exchange. No NVW1 parser, session,
/// source, input grant, or media callback exists on this ALPN.
@MainActor public final class InvitationExchange {
    private var listener: NWListener?
    private weak var sharedListener: QUICHost?
    private var admitted: NWConnectionGroup?
    private var incoming: QUICStream?
    private var connection: NWConnection?
    private var timeout: Task<Void, Never>?
    private var finished = false
    private var candidate: Fingerprint?
    public private(set) var viewerKind: HostViewer.Kind = .device
    public var onListening: ((UInt16) -> Void)?
    public var onCandidate: ((Fingerprint) -> Void)?
    public var onFinish: ((Result<Fingerprint, Fault>) -> Void)?
    private let invitation: Invitation
    private let gate: InvitationGate
    private let route: LAN
    private let identity: DeviceIdentity
    private let server: Bool

    private init(_ offer: Invitation, route: LAN, identity: DeviceIdentity, server: Bool) {
        self.invitation = offer
        self.route = route
        self.identity = identity
        self.server = server
        gate = InvitationGate(offer)
    }

    public static func host(_ offer: Invitation, route: LAN, identity: DeviceIdentity,
                            live: QUICHost? = nil) throws -> InvitationExchange {
        guard !route.loopback, offer.addresses.contains(route.address), offer.host == identity.pin else {
            throw Fault.unauthorized
        }
        return try listening(offer, route: route, identity: identity, port: offer.port, live: live)
    }

    static func listening(_ offer: Invitation, route: LAN, identity: DeviceIdentity, port: UInt16, live: QUICHost? = nil) throws
        -> InvitationExchange
    {
        guard offer.valid, offer.host == identity.pin, let local = NWEndpoint.Port(rawValue: port) else {
            throw Fault.unauthorized
        }
        let result = InvitationExchange(offer, route: route, identity: identity, server: true)
        if let live {
            try live.register(result, on: route)
            result.sharedListener = live
            return result
        }
        result.listener = try NWListener(
            using: TLS.parameters(lan: route, port: local, identity: identity, policy: .inviting))
        return result
    }

    public static func join(_ offer: Invitation, identity: DeviceIdentity, kind: HostViewer.Kind = .device)
        async throws -> (InvitationExchange, String)
    {
        let address = try await LAN.resolve(offer.addresses)
        try Task.checkCancellation()
        guard let route = LAN.route(to: address), !route.loopback else { throw Fault.bounds }
        return try (connecting(offer, identity: identity, address: address, port: offer.port, kind: kind), address)
    }

    static func connecting(_ offer: Invitation, identity: DeviceIdentity, address: String, port: UInt16,
                           kind: HostViewer.Kind = .device) throws -> InvitationExchange
    {
        guard offer.valid, offer.host != identity.pin, let lan = LAN.route(to: address), port > 0,
            let remote = NWEndpoint.Port(rawValue: port)
        else { throw Fault.unauthorized }
        let result = InvitationExchange(offer, route: lan, identity: identity, server: false)
        result.viewerKind = kind
        let params = try TLS.parameters(lan: lan, port: .any, identity: identity,
                                        policy: .joining(offer.host, deviceHint: kind.wireValue != 0))
        result.connection = NWConnection(host: NWEndpoint.Host(address), port: remote, using: params)
        return result
    }

    public func start() {
        guard !finished, timeout == nil, invitation.valid else {
            finish(.failure(.stale))
            return
        }
        let seconds = invitation.expires - min(invitation.expires, Invitation.now)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { self?.finish(.failure(.timeout)) }
        }
        if let listener {
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { [weak self] in
                    guard let self, !finished else { return }
                    switch state {
                    case .ready: if let port = self.listener?.port { onListening?(port.rawValue) }
                    case .failed, .waiting: finish(.failure(.transport))
                    default: break
                    }
                }
            }
            listener.newConnectionGroupHandler = { [weak self] group in
                MainActor.assumeIsolated { [weak self] in self?.admit(group) }
            }
            listener.start(queue: .main)
        } else if sharedListener != nil {
            onListening?(invitation.port)
        } else if let connection {
            open(connection)
        }
    }

    func admitLive(_ group: NWConnectionGroup, _ stream: QUICStream) {
        let link = stream.connection
        guard server, sharedListener != nil, !finished, invitation.valid, admitted == nil, connection == nil,
              route.accepts(link.endpoint) else {
            group.cancel()
            link.cancel()
            return
        }
        admitted = group
        incoming = stream
        connection = link
        stream.observe(state: { [weak self, weak link] status in
            DispatchQueue.main.async { [weak self] in
                guard let self, let link, !finished else { return }
                guard case .ready = status, let path = link.currentPath,
                      route.safe(path, peer: link.endpoint), invitation.valid,
                      let peer = TLS.peer(of: link, protocols: TLS.enrollmentProtocols) else {
                    return finish(.failure(.unauthorized))
                }
                exchange(link, peer: peer)
            }
        }, path: { [weak link, route] path in
            if let link, !route.safe(path, peer: link.endpoint) { link.cancel() }
        }, viability: { [weak link] viable in
            if !viable { link?.cancel() }
        })
    }

    private func admit(_ group: NWConnectionGroup) {
        guard !finished, admitted == nil else {
            group.cancel()
            return
        }
        admitted = group
        group.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                if case .failed = state { self?.finish(.failure(.transport)) }
            }
        }
        group.newConnectionHandler = { [weak self] link in
            MainActor.assumeIsolated { [weak self] in
                guard let self, !finished, connection == nil, route.accepts(link.endpoint) else {
                    link.cancel()
                    return
                }
                connection = link
                open(link)
            }
        }
        group.start(queue: .main)
    }
    private func open(_ link: NWConnection) {
        link.stateUpdateHandler = { [weak self, weak link] status in
            MainActor.assumeIsolated { [weak self] in
                guard let self, let link, !finished else { return }
                switch status {
                case .ready:
                    guard let path = link.currentPath, route.safe(path, peer: link.endpoint), invitation.valid,
                        let peer = TLS.peer(of: link, protocols: TLS.enrollmentProtocols)
                    else {
                        finish(.failure(.unauthorized))
                        return
                    }
                    exchange(link, peer: peer)
                case .failed, .waiting, .cancelled:
                    if !server, approved, let candidate {
                        finish(.success(candidate))
                    } else {
                        finish(.failure(.transport))
                    }
                default: break
                }
            }
        }
        link.pathUpdateHandler = { [weak self, weak link] path in
            MainActor.assumeIsolated { [weak self] in
                guard let self, let link, case .ready = link.state else { return }
                if !route.safe(path, peer: link.endpoint) { finish(.failure(.transport)) }
            }
        }
        link.start(queue: .main)
    }

    private func exchange(_ link: NWConnection, peer: Fingerprint) {
        guard let meta = link.metadata(definition: NWProtocolQUIC.definition) as? NWProtocolQUIC.Metadata,
              let alpn = meta.negotiatedALPN, TLS.enrollmentProtocols.contains(alpn) else {
            return finish(.failure(.unauthorized))
        }
        let tagged = alpn == TLS.deviceALPN
        if !server {
            guard peer == invitation.host else {
                finish(.failure(.unauthorized))
                return
            }
            var proof = InvitationGate.proof(invitation, viewer: identity.pin)
            if tagged { proof.append(viewerKind.wireValue) }
            transmit(proof)
        }
        let length = server ? (tagged ? 33 : 32) : 1
        link.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, end, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, !finished else { return }
                guard let data, data.count == length, !end, error == nil, invitation.valid else {
                    finish(.failure(.unauthorized))
                    return
                }
                if server {
                    guard gate.consume(data.prefix(32), viewer: peer) else {
                        finish(.failure(.unauthorized))
                        return
                    }
                    candidate = peer
                    if tagged, let tag = data.last { viewerKind = .init(wireValue: tag) }
                    onCandidate?(peer)
                    waitForReceipt()
                } else if data == Data([1]) {
                    // A contentProcessed callback can precede actual delivery. Let the
                    // host consume the receipt and close before releasing this stream.
                    approved = true
                    candidate = peer
                    transmit(Data([2]))
                    link.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                        DispatchQueue.main.async { self?.finish(.success(peer)) }
                    }
                } else {
                    finish(.failure(.unauthorized))
                }
            }
        }
    }

    private var approved = false
    private func waitForReceipt() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] data, _, _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, !finished else { return }
                if approved, invitation.valid, data == Data([2]), let candidate {
                    finish(.success(candidate))
                } else {
                    finish(.failure(.closed))
                }
            }
        }
    }
    /// Send approval after local review. Only a valid receipt completes enrollment.
    public func approve(_ peer: Fingerprint) {
        guard server, !finished, !approved, peer == candidate, invitation.valid else { return }
        approved = true
        transmit(Data([1]))
    }
    private func transmit(_ data: Data) {
        connection?.send(
            content: data,
            completion: .contentProcessed { [weak self] error in
                DispatchQueue.main.async { [weak self] in
                    if error != nil { self?.finish(.failure(.transport)) }
                }
            })
    }
    public func cancel() { finish(.failure(.closed)) }
    private func finish(_ result: Result<Fingerprint, Fault>) {
        guard !finished else { return }
        finished = true
        sharedListener?.unregister(self)
        timeout?.cancel()
        listener?.cancel()
        admitted?.cancel()
        connection?.cancel()
        onFinish?(result)
    }
    deinit {
        timeout?.cancel()
        listener?.cancel()
        admitted?.cancel()
        connection?.cancel()
    }
}
