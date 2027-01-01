import Darwin
import Foundation
import Network
import SharedProtocol

/// Only numeric, validated endpoints are passed to Network.framework. A DNS name is a
/// convenience for the user, never a way to change the allowed address space or TLS pin.
public struct LAN: Equatable, Sendable {
    public let address: String
    public let interface: String
    private let mask: Data
    public var loopback: Bool { interface == "lo0" }
    public var tunnel: Bool { interface.hasPrefix("utun") }
    public var overlay: Bool { tunnel || Self.isCGNAT(address) || Self.ula(address) != nil }
    public var label: String {
        if loopback { return "This Mac only" }
        if overlay { return "Tailscale / Overlay" }
        return "LAN"
    }
    public static let loopbackOnly = LAN(
        address: IPv4Address.loopback.debugDescription, interface: "lo0", mask: Data(repeating: 255, count: 4))
    public static func isPrivate(_ x: UInt32) -> Bool {
        x >> 24 == 10 || x >> 20 == 0xac1 || x >> 16 == 0xc0a8
    }
    public static func ipv4(_ s: String) -> UInt32? {
        guard (7...15).contains(s.utf8.count), let ip = IPv4Address(s), ip.debugDescription == s else { return nil }
        return ip.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
    public static func isCGNAT(_ text: String) -> Bool {
        guard let n = ipv4(text) else { return false }
        return n & 0xffc0_0000 == 0x6440_0000
    }
    private static func ula(_ s: String) -> IPv6Address? {
        guard s.utf8.count <= 39, !s.contains("%"), !s.contains("\0"), !s.contains("."), let ip = IPv6Address(s),
            let first = ip.rawValue.first, first & 0xfe == 0xfc
        else { return nil }
        return ip
    }
    public static func numeric(_ s: String) -> String? {
        if let n = ipv4(s), isPrivate(n) || isCGNAT(s) { return s }
        return ula(s)?.debugDescription
    }
    public static func isPrivateName(_ s: String) -> Bool {
        guard s.utf8.count <= 253, s.utf8.allSatisfy({ $0 < 128 }) else { return false }
        let name = s.lowercased()
        guard name != "localhost", !name.hasSuffix(".localhost"),
            [".ts.net", ".local", ".lan", ".internal", ".home.arpa", ".private"].contains(where: name.hasSuffix)
        else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }
    public static func overlayDestination(_ value: String) -> Bool {
        isCGNAT(value) || ula(value) != nil || (isPrivateName(value) && value.lowercased().hasSuffix(".ts.net"))
    }
    public static func validCandidate(_ s: String) -> Bool { numeric(s) != nil || isPrivateName(s) }

    private static func bytes(_ address: String) -> Data? {
        if ipv4(address) != nil { return IPv4Address(address)?.rawValue }
        return ula(address)?.rawValue
    }
    public func allows(_ s: String) -> Bool {
        if loopback { return s == address }
        guard let peer = Self.numeric(s), peer != address, let local = Self.bytes(address),
            let remote = Self.bytes(peer), local.count == remote.count, local.count == mask.count
        else { return false }
        // Peer-to-peer VPN addresses often have /32 or /128 netmasks. Still bind to
        // the chosen tunnel's own address and require a private numeric peer.
        if tunnel { return true }
        for i in local.indices where local[i] & mask[i] != remote[i] & mask[i] { return false }
        if remote.count == 4 {
            guard !remote.indices.allSatisfy({ remote[$0] & ~mask[$0] == 0 }),
                !remote.indices.allSatisfy({ remote[$0] & ~mask[$0] == ~mask[$0] })
            else { return false }
        }
        return true
    }

    static func candidate(address: String, interface: String, mask: Data) -> LAN? {
        guard interface.hasPrefix("en") || interface.hasPrefix("utun"),
            let ip = numeric(address), let bytes = bytes(ip), bytes.count == mask.count,
            interface.hasPrefix("utun") || mask.contains(where: { $0 != 0 })
        else { return nil }
        return LAN(address: ip, interface: interface, mask: mask)
    }
    private static func raw(_ p: UnsafePointer<sockaddr>, family: Int32) -> Data? {
        switch family {
        case AF_INET:
            return p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin_addr) { Data($0) }
            }
        case AF_INET6:
            return p.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { Data($0) }
            }
        default: return nil
        }
    }
    private static func ip(_ p: UnsafePointer<sockaddr>) -> String? {
        guard let bytes = raw(p, family: Int32(p.pointee.sa_family)) else { return nil }
        if bytes.count == 4 { return IPv4Address(bytes)?.debugDescription }
        return IPv6Address(bytes)?.debugDescription
    }
    /// A private direct listener needs a contiguous prefix and a bounded
    /// unicast range on the same physical interface as the certificate host.
    public var directPrefix: UInt8? {
        guard !loopback, !overlay, let ip = Self.ipv4(address), mask.count == 4 else { return nil }
        let bits = mask.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let prefix = bits.nonzeroBitCount
        guard (1...30).contains(prefix), bits == UInt32.max << (32 - prefix),
              Self.isPrivate(ip & bits), Self.isPrivate(ip | ~bits),
              ip & ~bits != 0, ip & ~bits != ~bits else { return nil }
        return UInt8(prefix)
    }

    /// Never silently opt in to a VPN, public lookup or relay. Prefer the
    /// built-in interface when more than one local IPv4 network is usable.
    public static func pairingRoute(in routes: [LAN]) -> LAN? {
        let local = routes.filter { !$0.loopback && !$0.tunnel && !$0.overlay }
        return local.first { $0.interface == "en0" } ?? local.first
    }

    public static func interfaces() -> [LAN] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found = [LAN]()
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = entry.pointee
            guard a.ifa_flags & UInt32(IFF_UP) != 0, let addr = a.ifa_addr, let netmask = a.ifa_netmask,
                let text = ip(addr), let mask = raw(netmask, family: Int32(addr.pointee.sa_family)),
                let route = candidate(address: text, interface: String(cString: a.ifa_name), mask: mask),
                !found.contains(where: { $0.address == text })
            else { continue }
            found.append(route)
        }
        return found
    }
    public static func route(to remote: String) -> LAN? {
        if remote == loopbackOnly.address { return .loopbackOnly }
        return select([remote], on: interfaces())?.route
    }
    public static func select(_ addresses: [String], on routes: [LAN]) -> (address: String, route: LAN)? {
        for address in addresses {
            guard let numeric = numeric(address), !routes.contains(where: { $0.address == numeric }) else { continue }
            // utun devices often use host masks. Prefer a directly connected
            // subnet, otherwise match the overlay's prefix instead of picking
            // whichever VPN happened to enumerate first. The actual path is
            // still checked against the bound address at ready and on changes.
            guard let destination = bytes(numeric) else { continue }
            let matches = routes.filter { $0.allows(numeric) }
            func score(_ route: LAN) -> Int {
                if !route.tunnel { return 256 }
                guard let local = bytes(route.address) else { return -1 }
                var prefix = 0
                for (a, b) in zip(destination, local) {
                    prefix += (a ^ b).leadingZeroBitCount
                    if a != b { break }
                }
                return prefix
            }
            if let route = matches.max(by: { score($0) < score($1) }) { return (numeric, route) }
        }
        return nil
    }
    public static func resolve(_ candidates: [String]) async throws -> String {
        guard (1...8).contains(candidates.count), candidates.allSatisfy(validCandidate) else { throw Fault.bounds }
        return try await Task.detached(priority: .userInitiated) {
            let routes = interfaces()
            for candidate in candidates {
                if let address = select([candidate], on: routes)?.address { return address }
                guard isPrivateName(candidate) else { continue }
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_DGRAM
                var head: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(candidate, nil, &hints, &head) == 0, let first = head else { continue }
                defer { freeaddrinfo(first) }
                for entry in sequence(first: first, next: { $0.pointee.ai_next }).prefix(32) {
                    guard let addr = entry.pointee.ai_addr, let value = ip(addr) else { continue }
                    if let selected = select([value], on: routes) { return selected.address }
                }
            }
            throw Fault.transport
        }.value
    }
    private static func ipString(_ endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let value): return IPv4Address(value.rawValue)?.debugDescription
        case .ipv6(let value): return IPv6Address(value.rawValue)?.debugDescription
        default: return nil
        }
    }
    func accepts(_ endpoint: NWEndpoint) -> Bool {
        guard let address = Self.ipString(endpoint) else { return false }
        return allows(address)
    }
    public func safe(_ path: NWPath, peer: NWEndpoint) -> Bool {
        guard path.status == .satisfied, Self.ipString(path.localEndpoint) == address,
            let actual = Self.ipString(path.remoteEndpoint), actual == Self.ipString(peer), allows(actual)
        else { return false }
        if loopback { return path.usesInterfaceType(.loopback) }
        if tunnel {
            return path.usesInterfaceType(.other) || path.availableInterfaces.contains { $0.name == interface }
        }
        guard !path.usesInterfaceType(.cellular), !path.usesInterfaceType(.other) else { return false }
        #if os(iOS)
        return path.usesInterfaceType(.wifi)
        #else
        return path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
        #endif
    }
}
