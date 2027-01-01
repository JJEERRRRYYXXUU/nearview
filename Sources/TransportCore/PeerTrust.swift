import Foundation
import SharedProtocol

/// Saved by the same non-synchronizing platform store as legacy pins. The
/// encoded record is public-key material and routing hints, never a ticket.
public struct PeerTarget: Equatable, Sendable {
    public let pin: Fingerprint
    public let record: String
    public init(pin: Fingerprint, record: String) {
        self.pin = pin
        self.record = record
    }
}

public struct PeerOffer: Sendable {
    public let pin: Fingerprint
    public let expires: UInt64
    public let code: String
    public let hasLAN: Bool
    public let customRelays: [String]
    public let hostPlatform: HostPlatform
    public init(pin: Fingerprint, expires: UInt64, code: String, hasLAN: Bool, customRelays: [String] = [],
                hostPlatform: HostPlatform = .macos) {
        self.hostPlatform = hostPlatform
        self.customRelays = customRelays
        self.hasLAN = hasLAN
        self.pin = pin
        self.expires = expires
        self.code = code
    }
    public var valid: Bool { Date().timeIntervalSince1970 < Double(expires) }
}

public protocol PeerApproval: AnyObject, Sendable {
    var candidate: PeerTarget { get }
    var current: Bool { get }
    func approve() throws
    func deny()
}

public protocol PairingEndpoint: AnyObject, Sendable {
    func issue() throws -> PeerOffer
    func request() throws -> any PeerApproval
    func enroll(_ offer: PeerOffer) throws -> PeerTarget
    func stopAccepting()
    func shutdown()
}

public extension PairingEndpoint {
    func stopAccepting() {}
}

public protocol PeerSecret: AnyObject, Sendable {
    var pin: Fingerprint { get }
    func pairing(host: Bool, policy: String) throws -> any PairingEndpoint
    func listen(for target: PeerTarget, policy: String) throws -> any DirectListener
    func listen(for target: PeerTarget, on route: LAN) throws -> any DirectListener
    func connect(to target: PeerTarget, policy: String) throws -> any DirectTransport
}

public protocol PeerEngine: Sendable {
    func generate() -> Data
    func restore(_ data: Data) throws -> any PeerSecret
    func preview(_ code: String) throws -> PeerOffer
    func target(_ saved: String) throws -> PeerTarget
    func valid(policy: String) -> Bool
    func probe(_ urls: [String]) throws -> [UInt32?]
}
