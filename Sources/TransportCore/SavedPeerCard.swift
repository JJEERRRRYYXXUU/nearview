import Foundation
import SharedProtocol

/// A display hint only. All routes and permissions still use the authenticated peer.
public enum HostPlatform: String, CaseIterable, Codable, Sendable {
    case macos, windows, linux, unknown
    public var title: String {
        switch self {
        case .macos: "Mac"
        case .windows: "Windows PC"
        case .linux: "Linux PC"
        case .unknown: "Computer"
        }
    }
    public var symbol: String {
        switch self {
        case .macos: "desktopcomputer"
        case .windows: "pc"
        case .linux: "terminal"
        case .unknown: "display"
        }
    }
}

/// Optional presentation data for a verified peer. The saved address is a
/// convenience only. Connection setup still validates the route and both pins.
public struct SavedPeerCard: Codable, Equatable, Sendable {
    private let peer: String
    private var routeName: String?
    private var host_platform: HostPlatform?
    public var platform: HostPlatform {
        get { host_platform ?? .macos }
        set { host_platform = newValue }
    }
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
