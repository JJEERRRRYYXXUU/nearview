import Foundation

/// Local classification from the selected QUIC path. Never a literal route,
/// relay origin, interface name, or remote address.
public enum TransportRoute: String, Sendable, Equatable {
    case lan = "LAN"
    case direct = "Direct P2P"
    case relay = "Public Relay"
    case customRelay = "Custom Relay"
}

public struct TransportSample: Equatable, Sendable {
    public let route: TransportRoute
    public let rttMS, minimumMS, queueMS, loss: Double
    public init?(route: TransportRoute, rttMS: Double, minimumMS: Double, queueMS: Double, loss: Double) {
        guard minimumMS > 0, minimumMS <= rttMS, rttMS <= 30_000, queueMS >= 0,
            queueMS + minimumMS <= 30_000, (0...1).contains(loss)
        else { return nil }
        self.route = route
        self.rttMS = rttMS
        self.minimumMS = minimumMS
        self.queueMS = queueMS
        self.loss = loss
    }
}
