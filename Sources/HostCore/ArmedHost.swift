#if os(macOS)
import Foundation
import InputCore
import SharedProtocol
import TransportCore

/// One attended Start owns the listener. Each admitted viewer has its own
/// publisher, encoder, source, clipboard and permission ledger. Nothing is
/// captured during the intervals between viewers.
@MainActor public final class ArmedHost {
    public enum Phase: Equatable { case idle, waiting, attached, stopped }
    public private(set) var phase = Phase.idle
    public private(set) var viewer: Publisher?
    public private(set) var port: UInt16?
    public var onWaiting: (() -> Void)?
    public var onFailure: ((Fault) -> Void)?
    public nonisolated let generation = nonce()
    nonisolated let approval = InteractiveApproval()
    public var keepsInteractive: Bool { approval.permits(generation, peer: peer.display) }
    public func forgetInteractive() { approval.forget() }
    private let listeners: Locked<[QUICHost]>
    private let admitted: Locked<(QUICHost, Fingerprint)>
    nonisolated var listener: QUICHost { admitted.snapshot.0 }
    public nonisolated var lan: LAN? { listener.lan }
    public nonisolated var peer: Fingerprint { admitted.snapshot.1 }

    /// A fallback transport shares this generation and its single admission
    /// gate. It never owns an independent publisher or control lease.
    public func include(_ other: QUICHost) throws {
        guard phase == .idle, endpoint(direct: other.isDirect) == nil else { throw Fault.state }
        listeners.withLock { $0.append(other) }
    }
    public func endpoint(direct: Bool) -> QUICHost? {
        listeners.snapshot.first { $0.isDirect == direct }
    }
    public func setViewers(_ viewers: [HostViewer]) throws {
        guard phase != .stopped else { throw Fault.closed }
        for endpoint in listeners.snapshot { try endpoint.setViewers(viewers) }
        if !listener.permits(peer) {
            approval.forget()
            if phase == .attached { stop() }
        }
    }
    private var activity: NSObjectProtocol?
    private var prepare: ((ArmedHost) throws -> Publisher)?

    public init(
        lan: LAN, port: UInt16 = QUICLink.port, identity: DeviceIdentity,
        peer: Fingerprint, advertise: Bool = false
    ) throws {
        let primary = try QUICHost(lan: lan, port: port, identity: identity, peer: peer, advertise: advertise)
        listeners = Locked([primary])
        admitted = Locked((primary, peer))
    }
    public init(direct: any DirectListener) {
        let primary = QUICHost(direct: direct)
        listeners = Locked([primary])
        admitted = Locked((primary, direct.peer))
    }
    public func start(prepare: @escaping (ArmedHost) throws -> Publisher) {
        guard phase == .idle else { return }
        self.prepare = prepare
        phase = .waiting
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Keep the paired viewer listener available during attended sharing")
        for endpoint in listeners.snapshot { start(endpoint) }
    }

    private func start(_ listener: QUICHost) {
        listener.onReady = { [weak self, weak listener] port in
            DispatchQueue.main.async {
                // A secondary transport must never replace the primary
                // listener’s port or announce a second waiting transition.
                guard let self, let listener, self.phase != .stopped,
                      self.listeners.snapshot.first === listener else { return }
                self.port = port
                if self.phase == .waiting { self.onWaiting?() }
            }
        }
        listener.onFailure = { [weak self] fault in
            DispatchQueue.main.async { self?.fail(fault) }
        }
        listener.onAccept = { [weak self, weak listener] link in
            DispatchQueue.main.async {
                guard let self, let listener, self.phase == .waiting, let prepare = self.prepare,
                      listener.permits(link.pinnedPeer), !link.isClosed else {
                    link.close()
                    listener?.retire(link) {}
                    return
                }
                if self.listener !== listener || self.peer != link.pinnedPeer { self.approval.forget() }
                self.admitted.withLock { $0 = (listener, link.pinnedPeer) }
                do {
                    let next = try prepare(self)
                    guard next.sharingGeneration == self.generation else { throw Fault.state }
                    self.viewer = next
                    self.phase = .attached
                    next.onDrained = { [weak self, weak next] in
                        DispatchQueue.main.async {
                            guard let self, let next, self.viewer === next, self.phase == .attached else { return }
                            self.viewer = nil
                            self.phase = .waiting
                            self.onWaiting?()
                        }
                    }
                    next.attach(link)
                } catch {
                    link.close()
                    self.fail(error as? Fault ?? .hardware)
                }
            }
        }
        listener.start()
    }
    public func stop() {
        guard phase != .stopped else { return }
        approval.finish()
        phase = .stopped
        prepare = nil
        let old = viewer
        viewer = nil
        old?.endSharing()
        listeners.snapshot.forEach { $0.stop() }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }
    private func fail(_ why: Fault) {
        guard phase != .stopped else { return }
        stop()
        onFailure?(why)
    }
    deinit {
        approval.finish()
        listeners.snapshot.forEach { $0.stop() }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
#endif
