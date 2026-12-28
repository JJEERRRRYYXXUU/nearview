import Darwin
import Foundation
import Network
import SharedProtocol

public struct LAN: Equatable {
    public let address: String
    private let local: UInt32, mask: UInt32
    public var loopback: Bool { local == INADDR_LOOPBACK }
    public static let loopbackOnly = LAN(
        address: IPv4Address.loopback.debugDescription, local: INADDR_LOOPBACK, mask: 0xffff_ffff)
    public static func isPrivate(_ x: UInt32) -> Bool {
        x >> 24 == 10 || x >> 20 == 0xac1 || x >> 16 == 0xc0a8
    }
    public static func ipv4(_ s: String) -> UInt32? {
        guard let ip = IPv4Address(s), ip.debugDescription == s else { return nil }
        return ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    public func allows(_ s: String) -> Bool {
        guard let peer = Self.ipv4(s) else { return false }
        if loopback { return s == address }
        return Self.isPrivate(peer) && peer != local && peer & mask == local & mask && (peer & ~mask) != 0
            && (peer & ~mask) != ~mask
    }
    public static func interfaces() -> [LAN] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found = [LAN]()
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = entry.pointee
            guard a.ifa_flags & UInt32(IFF_UP) != 0, a.ifa_flags & UInt32(IFF_POINTOPOINT) == 0,
                String(cString: a.ifa_name).hasPrefix("en"), let addr = a.ifa_addr, let netmask = a.ifa_netmask,
                addr.pointee.sa_family == AF_INET
            else { continue }
            let local = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
            }
            guard isPrivate(local), mask != 0 else { continue }
            let text = [24, 16, 8, 0].map { String((local >> $0) & 255) }.joined(separator: ".")
            found.append(LAN(address: text, local: local, mask: mask))
        }
        return found
    }
    public static func route(to remote: String) -> LAN? {
        if remote == loopbackOnly.address { return .loopbackOnly }
        return interfaces().first { $0.allows(remote) }
    }
    private static func ipString(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(.ipv4(let ip), _) = endpoint else { return nil }
        return ip.rawValue.map { String($0) }.joined(separator: ".")
    }
    func accepts(_ endpoint: NWEndpoint) -> Bool {
        guard let address = Self.ipString(endpoint) else { return false }
        return allows(address)
    }
    public func safe(_ path: NWPath, peer: NWEndpoint) -> Bool {
        guard path.status == .satisfied, !path.usesInterfaceType(.cellular),
            Self.ipString(path.localEndpoint) == address,
            let actual = Self.ipString(path.remoteEndpoint), actual == Self.ipString(peer), allows(actual)
        else { return false }
        if loopback { return path.usesInterfaceType(.loopback) }
        #if os(iOS)
        return path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.other)
        #else
        return (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            && !path.usesInterfaceType(.other)
        #endif
    }
}
