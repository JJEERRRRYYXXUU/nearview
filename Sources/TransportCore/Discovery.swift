import Foundation
import Network
import SharedProtocol

/// Bonjour only suggests an address. Connection, path validation and mutual
/// certificate verification are identical to the hand-entered address path.
public enum Discovery {
    public static let type = "_nearview._udp"
    public static let domain = "local."

    public static func record(address: String) throws -> NWTXTRecord {
        guard let ip = LAN.ipv4(address), LAN.isPrivate(ip) else { throw Fault.bounds }
        return NWTXTRecord(["v": "1", "ip": address])
    }
    public static func address(in record: NWTXTRecord) -> String? {
        let values = record.dictionary
        guard values.count == 2, values["v"] == "1", let ip = values["ip"], ip.utf8.count <= 15,
            let value = LAN.ipv4(ip), LAN.isPrivate(value)
        else { return nil }
        return ip
    }
    public static func service(on lan: LAN, port: UInt16, enabled: Bool) throws -> NWListener.Service? {
        guard enabled else { return nil }
        guard !lan.loopback, !lan.overlay, port == QUICLink.port else { throw Fault.unauthorized }
        return try NWListener.Service(
            name: "Nearview-" + String(UUID().uuidString.prefix(8)),
            type: type, domain: domain, txtRecord: record(address: lan.address))
    }
}
