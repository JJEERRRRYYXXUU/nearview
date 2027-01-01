import Foundation
import Network
import SharedProtocol
import TransportCore

#if NEARVIEW_NATIVE_PEER
import NearviewCore
#endif

/// Available to native Apple clients. Protocol-only builds keep the LAN fallback.
public enum NativePeers {
    public static var engine: (any PeerEngine)? {
        #if NEARVIEW_NATIVE_PEER
        Engine()
        #else
        nil
        #endif
    }
}

#if NEARVIEW_NATIVE_PEER
private struct Engine: PeerEngine {
    func generate() -> Data { PeerKey.generate().recordForKeystore() }
    func restore(_ data: Data) throws -> any PeerSecret {
        try Key(PeerKey.restore(seed: data))
    }
    func preview(_ code: String) throws -> PeerOffer {
        let detail: PeerPreview
        do { detail = try peerPreview(code: code) }
        catch ViewerError.Expired { throw Fault.stale }
        return try PeerOffer(
            pin: Fingerprint(detail.fingerprint), expires: detail.expires, code: code, hasLAN: detail.lan,
            customRelays: detail.customRelays, hostPlatform: HostPlatform(rawValue: detail.hostPlatform) ?? .unknown)
    }
    func target(_ saved: String) throws -> PeerTarget {
        let peer = try peerTarget(saved: saved)
        return try PeerTarget(pin: Fingerprint(peer.fingerprint), record: peer.address)
    }
    func probe(_ urls: [String]) throws -> [UInt32?] { try probeRelays(urls: urls).map(\.rttMs) }
    func valid(policy: String) -> Bool { validPeerPolicy(value: policy) }
}

private final class Key: PeerSecret {
    let key: PeerKey
    let pin: Fingerprint
    init(_ key: PeerKey) throws {
        self.key = key
        pin = try Fingerprint(key.fingerprint())
    }
    func pairing(host: Bool, policy: String) throws -> any PairingEndpoint {
        try PairingNode(host ? key.enrollment(policy: policy) : key.viewer(policy: policy))
    }
    func listen(for target: PeerTarget, policy: String) throws -> any DirectListener {
        guard try Engine().target(target.record) == target else { throw Fault.unauthorized }
        return try Listener(key.host(policy: policy, allowed: target.record), peer: target.pin)
    }
    func listen(for target: PeerTarget, on route: LAN) throws -> any DirectListener {
        guard let prefix = route.directPrefix, LAN.interfaces().contains(route),
              try Engine().target(target.record) == target else { throw Fault.unauthorized }
        let node = try key.localHost(allowed: target.record, address: route.address, prefix: prefix)
        return Listener(node, peer: target.pin)
    }
    func connect(to target: PeerTarget, policy: String) throws -> any DirectTransport {
        guard try Engine().target(target.record) == target else { throw Fault.unauthorized }
        let node = try key.viewer(policy: policy)
        do {
            let connection = try node.dial(saved: target.record)
            return Channel(connection, peer: target.pin, viewer: node)
        } catch {
            node.shutdown()
            throw Fault.transport
        }
    }
}

private final class PairingNode: PairingEndpoint {
    let node: PeerNode
    init(_ node: PeerNode) { self.node = node }
    func issue() throws -> PeerOffer { try Engine().preview(node.issue()) }
    func request() throws -> any PeerApproval { try Approval(node.request()) }
    func enroll(_ offer: PeerOffer) throws -> PeerTarget {
        try enroll(offer, kind: .device)
    }
    func enroll(_ offer: PeerOffer, kind: HostViewer.Kind) throws -> PeerTarget {
        let peer = try node.enrollDevice(code: offer.code, confirmed: offer.pin.display, kind: kind.tag)
        let target = try Engine().target(peer.address)
        guard target.pin == offer.pin else { throw Fault.unauthorized }
        return target
    }
    func stopAccepting() { node.stopAdmission() }
    func shutdown() { node.shutdown() }
}

private final class Approval: PeerApproval {
    let pending: PeerRequest
    var viewerKind: HostViewer.Kind { .init(tag: pending.viewerKind()) }
    let candidate: PeerTarget
    init(_ pending: PeerRequest) throws {
        self.pending = pending
        candidate = try Engine().target(pending.peer().address)
    }
    var current: Bool { pending.current() }
    func approve() throws { try pending.approve() }
    func deny() { pending.deny() }
}

private final class Listener: DirectListener, @unchecked Sendable {
    let node: PeerNode
    let peer: Fingerprint
    private let monitor = NWPathMonitor()
    init(_ node: PeerNode, peer: Fingerprint) {
        self.node = node
        self.peer = peer
        monitor.pathUpdateHandler = { [weak node] _ in node?.notifyNetworkChange() }
        monitor.start(queue: DispatchQueue(label: "nearview.host.path"))
    }
    func setViewers(_ targets: [PeerTarget]) throws {
        for target in targets where try Engine().target(target.record) != target { throw Fault.unauthorized }
        try node.setViewers(records: targets.map(\.record))
    }
    func liveEnrollment() throws -> any PairingEndpoint {
        try PairingNode(node.liveEnrollment())
    }
    func accept() throws -> any DirectTransport {
        let io = try node.accept()
        let credential = io.authenticatedPeer()
        return try Channel(io, peer: Fingerprint(credential.fingerprint))
    }
    func stopAdmission() {
        monitor.cancel()
        node.stopAdmission()
    }
    func shutdown() { node.shutdown() }
}

private final class Channel: DirectTransport {
    let io: PeerConnection
    let peer: Fingerprint
    let viewer: PeerNode?
    private let closed = Locked(false)
    init(_ io: PeerConnection, peer: Fingerprint, viewer: PeerNode? = nil) {
        self.io = io
        self.peer = peer
        self.viewer = viewer
    }
    var supportsPointer: Bool { io.pointerSupported() }
    func readPointer() throws -> Data { try io.readPointer() }
    func sendPointer(_ data: Data) -> Bool { io.sendPointer(data: data) }
    func read(lane: UInt8) throws -> Data { try io.readPacket(lane: lane) }
    func write(lane: UInt8, data: Data, kbps: UInt32) throws {
        try io.writePacket(lane: lane, data: data, kbps: kbps)
    }
    func finish(lane: UInt8) throws { try io.finishLane(lane: lane) }
    func sample() -> TransportSample? {
        guard let value = io.path() else { return nil }
        let route: TransportRoute
        switch value.route {
        case .lan: route = .lan
        case .direct: route = .direct
        case .relay: route = .relay
        case .customRelay: route = .customRelay
        }
        return TransportSample(
            route: route, rttMS: value.rttMs, minimumMS: value.minimumMs, queueMS: value.queueMs, loss: value.loss)
    }
    func notifyNetworkChange() { viewer?.notifyNetworkChange() }
    func disconnect() {
        guard
            closed.withLock({ flag in
                if flag { return false }
                flag = true
                return true
            })
        else { return }
        io.disconnect()
        if let viewer { DispatchQueue.global(qos: .userInitiated).async { viewer.shutdown() } }
    }
    deinit { disconnect() }
}
#endif
