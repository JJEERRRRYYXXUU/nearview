import Foundation
import SharedProtocol

/// The Rust endpoint pins the entire Ed25519 ID before returning a channel.
/// The display fingerprint is an additional UI and selection check.
public protocol DirectTransport: AnyObject, Sendable {
    var peer: Fingerprint { get }
    var supportsPointer: Bool { get }
    func readPointer() throws -> Data
    func sendPointer(_ data: Data) -> Bool
    func read(lane: UInt8) throws -> Data
    func write(lane: UInt8, data: Data, kbps: UInt32) throws
    func finish(lane: UInt8) throws
    func sample() -> TransportSample?
    func notifyNetworkChange()
    func disconnect()
}

public extension DirectTransport {
    var supportsPointer: Bool { false }
    func readPointer() throws -> Data { throw Fault.unsupported }
    func sendPointer(_ data: Data) -> Bool { false }
}

public protocol DirectListener: AnyObject, Sendable {
    var peer: Fingerprint { get }
    func accept() throws -> any DirectTransport
    func setViewers(_ targets: [PeerTarget]) throws
    func liveEnrollment() throws -> any PairingEndpoint
    func stopAdmission()
    func shutdown()
}

public extension DirectListener {
    func setViewers(_ targets: [PeerTarget]) throws {
        guard targets.count == 1, targets.first?.pin == peer else { throw Fault.unsupported }
    }
    func liveEnrollment() throws -> any PairingEndpoint { throw Fault.unsupported }
}

enum StreamLane: UInt8 {
    case primary, control, audio, clipboard

    init(_ kind: Kind) {
        switch kind {
        case .audioJoin, .opus: self = .audio
        case .textConsent, .textPayload: self = .clipboard
        case .feedbackJoin: self = .control
        default: self = kind.usesFeedback ? .control : .primary
        }
    }

    /// Rust bounds the allocation before it reads a payload. Check the frame
    /// again at this boundary without splitting and reassembling large IDRs.
    func parse(_ data: Data, server: Bool) throws -> Packet {
        guard data.count >= Packet.header else { throw Fault.malformed }
        let (kind, session, id, length) = try Packet.parseHeader(data.prefix(Packet.header))
        guard data.count == Packet.header + length, StreamLane(kind) == self,
            server ? kind.fromClient : kind.fromHost
        else { throw Fault.unauthorized }
        return try Packet(kind, session: session, id: id, body: Data(data.dropFirst(Packet.header)))
    }
}
