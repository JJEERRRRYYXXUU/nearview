import Foundation
import SharedProtocol

/// Optional presentation data for a verified peer. The saved address is a
/// convenience only. Connection setup still validates the route and both pins.
public struct SavedPeerCard: Codable, Equatable, Sendable {
    private let peer: String
    private var routeName: String?
    public var name: String
    public var address: String
    public var port: UInt16
    public var route: TransportRoute? {
        get { routeName.flatMap(TransportRoute.init(rawValue:)) }
        set { routeName = newValue?.rawValue }
    }

    public init(_ pin: Fingerprint) {
        peer = pin.display
        name = ""
        address = ""
        port = QUICLink.port
    }
    public static func validName(_ value: String) -> Bool {
        value.count <= 48 && value.utf8.count <= 192
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl }
    }
    func matches(_ pin: Fingerprint, direct: Bool) -> Bool {
        peer == pin.display && port > 0 && Self.validName(name)
            && (address.isEmpty || (!direct && LAN.validCandidate(address)))
            && (routeName == nil || route != nil)
    }
}
