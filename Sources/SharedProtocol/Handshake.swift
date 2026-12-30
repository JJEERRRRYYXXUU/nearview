import Foundation

/// ALPN selects the message grammar inside the authenticated connection.
/// v0.1 implementations strictly reject any extra hello bits or view bytes.
public enum WireRevision: String, CaseIterable, Sendable {
    case current = "nearview/2"
    case legacy = "nearview/1"

    public func offer(_ supported: Capabilities) -> Capabilities {
        supported.intersection(self == .current ? .known : .legacy)
    }

    public func negotiate(_ offered: Capabilities, supported: Capabilities, spec: VideoSpec) throws -> Capabilities {
        let common = offer(offered).intersection(supported)
        guard common.supports(spec), common.contains(.h264) else { throw Fault.unsupported }
        // A v1 client cannot learn about a downgrade to untimed pictures.
        if self == .legacy, offered.contains(.metrics), !common.contains(.metrics) { throw Fault.unsupported }
        return common
    }

    public func reply(session: UInt64, geometry: Geometry, selected: Capabilities) throws -> Packet {
        guard geometry.width <= 1920, geometry.height <= 1080 else { throw Fault.unsupported }
        switch self {
        case .legacy: return try Packet(.view, session: session, id: 1, body: geometry.wire)
        case .current:
            return try Packet(.accepted, session: session, id: 1, body: geometry.wire + selected.wire)
        }
    }

    public func parse(_ packet: Packet, offered: Capabilities) throws -> (Geometry, Capabilities) {
        let geometry = try Geometry(wire: packet.body.prefix(12))
        guard geometry.width <= 1920, geometry.height <= 1080 else { throw Fault.unsupported }
        switch (self, packet.kind) {
        case (.legacy, .view): return (geometry, offer(offered))
        case (.current, .accepted):
            let selected = try Capabilities(wire: packet.body.suffix(2))
            guard selected.isSubset(of: offer(offered)) else { throw Fault.unsupported }
            return (geometry, selected)
        default: throw Fault.malformed
        }
    }
}
