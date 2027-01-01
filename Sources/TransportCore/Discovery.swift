import Foundation
import Network
import SharedProtocol
#if os(macOS)
import dnssd
#endif

/// Bonjour only suggests an address. Connection, path validation and mutual
/// certificate verification are identical to the hand-entered address path.
public enum Discovery {
    public static let type = "_nearview._udp"
    public static let domain = "local."

    public static func record(address: String, platform: HostPlatform? = nil) throws -> NWTXTRecord {
        guard let ip = LAN.ipv4(address), LAN.isPrivate(ip) else { throw Fault.bounds }
        var values = ["v": "1", "ip": address]
        if let platform { values["host_platform"] = platform.rawValue }
        return NWTXTRecord(values)
    }
    public static func platform(in record: NWTXTRecord) -> HostPlatform {
        guard address(in: record) != nil else { return .unknown }
        return record.dictionary["host_platform"].flatMap(HostPlatform.init(rawValue:)) ?? .macos
    }
    public static func address(in record: NWTXTRecord) -> String? {
        let values = record.dictionary
        let known = values.count == 2 || (values.count == 3 &&
            values["host_platform"].flatMap(HostPlatform.init(rawValue:)) != nil)
        guard known, values["v"] == "1", let ip = values["ip"], ip.utf8.count <= 15,
            let value = LAN.ipv4(ip), LAN.isPrivate(value)
        else { return nil }
        return ip
    }
    public static func nearby(_ addresses: [(String, HostPlatform)]) -> [String: HostPlatform] {
        let found = Dictionary(addresses, uniquingKeysWith: { $0 == $1 ? $0 : .unknown })
        return Dictionary(uniqueKeysWithValues: found.keys.sorted().prefix(8).map { ($0, found[$0] ?? .unknown) })
    }

    public static func service(on lan: LAN, port: UInt16, enabled: Bool) throws -> NWListener.Service? {
        guard enabled else { return nil }
        guard !lan.loopback, !lan.overlay, port == QUICLink.port else { throw Fault.unauthorized }
        return try NWListener.Service(
            name: "Nearview-" + String(UUID().uuidString.prefix(8)),
            type: type, domain: domain, txtRecord: record(address: lan.address, platform: .macos))
    }
}

#if os(macOS)
/// Frozen viewers accept exactly two TXT keys. Announce an anonymous alias
/// of the same opted-in listener on its selected private interface. Current
/// browsers coalesce both records by IP. This opens no additional listener.
final class LegacyDiscovery {
    private var registration: DNSServiceRef?

    init?(on lan: LAN, port: UInt16) {
        guard !lan.loopback, !lan.overlay, port == QUICLink.port,
              let record = try? Discovery.record(address: lan.address) else { return nil }
        let index = if_nametoindex(lan.interface)
        guard index != 0 else { return nil }
        let name = "Nearview-" + String(UUID().uuidString.prefix(8))
        let bytes = record.data
        let status = bytes.withUnsafeBytes {
            DNSServiceRegister(&registration, 0, index, name, Discovery.type, Discovery.domain, nil,
                               port.bigEndian, UInt16($0.count), $0.baseAddress, nil, nil)
        }
        guard status == 0 else { return nil }
    }

    deinit { if let registration { DNSServiceRefDeallocate(registration) } }
}
#endif
