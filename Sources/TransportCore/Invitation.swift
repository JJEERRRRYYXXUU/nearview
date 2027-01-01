import CryptoKit
import Foundation
import Security
import SharedProtocol

/// An invitation is a temporary credential. Never give it a Codable conformance
/// or include it in diagnostics. Only the two certificate pins may be persisted.
public struct Invitation: Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "Nearview invitation (private)" }
    public var debugDescription: String { description }
    public static let lifetime: UInt64 = 120
    private static let prefix = "nearview://pair/"
    public let addresses: [String], port: UInt16, host: Fingerprint, expires: UInt64
    let token: Data
    public private(set) var hostPlatform: HostPlatform?
    static var now: UInt64 { UInt64(Date().timeIntervalSince1970) }

    public static func issue(addresses: [String], port: UInt16, host: Fingerprint,
                             hostPlatform: HostPlatform? = nil) throws -> Self {
        var key = [UInt8](repeating: 0, count: 24)
        guard SecRandomCopyBytes(kSecRandomDefault, key.count, &key) == errSecSuccess else { throw Fault.hardware }
        var invitation = try Self(addresses: addresses, port: port, host: host, expires: now + lifetime, token: Data(key))
        invitation.hostPlatform = hostPlatform
        return invitation
    }
    init(addresses: [String], port: UInt16, host: Fingerprint, expires: UInt64, token: Data) throws {
        guard (1...8).contains(addresses.count), addresses.allSatisfy(LAN.validCandidate),
            Set(addresses.map { LAN.numeric($0) ?? $0.lowercased() }).count == addresses.count,
            port > 0, token.count == 24, token.contains(where: { $0 != 0 })
        else { throw Fault.bounds }
        self.addresses = addresses
        self.port = port
        self.host = host
        self.expires = expires
        self.token = token
    }
    public var valid: Bool { valid(at: Self.now) }
    func valid(at now: UInt64) -> Bool { expires > now && expires - now <= Self.lifetime }
    public var compact: String {
        var bytes = Bytes()
        bytes.u8(1)
        bytes.put(expires)
        bytes.put(port)
        bytes.append(host.bytes)
        bytes.append(token)
        bytes.u8(UInt8(addresses.count))
        for address in addresses {
            bytes.u8(UInt8(address.utf8.count))
            bytes.append(Data(address.utf8))
        }
        return Self.prefix
            + bytes.data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
            + (hostPlatform.map { "?host_platform=" + $0.rawValue } ?? "")
    }
    public init(_ compact: String) throws {
        try self.init(compact, at: Self.now)
    }
    /// A fixed clock for the cross-language conformance tests.
    init(_ compact: String, at now: UInt64) throws {
        guard compact.utf8.count <= 2800, compact.hasPrefix(Self.prefix) else { throw Fault.format }
        let fields = compact.components(separatedBy: "?host_platform=")
        let platform = fields.count == 2 ? HostPlatform(rawValue: fields[1]) : nil
        guard fields.count == 1 || platform != nil else { throw Fault.format }
        var base64 = fields[0].dropFirst(Self.prefix.count).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { throw Fault.format }
        var reader = Reader(data)
        guard try reader.read(UInt8.self) == 1 else { throw Fault.unsupported }
        let expires = try reader.read(UInt64.self)
        let port = try reader.read(UInt16.self)
        let host = try Fingerprint(reader.take(16).map { String(format: "%02x", $0) }.joined())
        let token = try reader.take(24)
        let count = try reader.read(UInt8.self)
        guard (1...8).contains(count) else { throw Fault.bounds }
        var addresses = [String]()
        for _ in 0..<count {
            let length = Int(try reader.read(UInt8.self))
            guard let value = try String(data: reader.take(length), encoding: .ascii) else { throw Fault.format }
            addresses.append(value)
        }
        try reader.end()
        try self.init(addresses: addresses, port: port, host: host, expires: expires, token: token)
        hostPlatform = platform
        guard self.compact == compact else { throw Fault.format }
        guard valid(at: now) else { throw Fault.stale }
    }
}

/// Compare using CryptoKit's constant-time authenticator and spend once under a lock.
/// Binding the proof to the actual TLS client leaf prevents transfer to another identity.
final class InvitationGate {
    let invitation: Invitation
    private let consumed = Locked(false)
    init(_ invitation: Invitation) { self.invitation = invitation }
    static func proof(_ invitation: Invitation, viewer: Fingerprint) -> Data {
        Data(
            HMAC<SHA256>.authenticationCode(
                for: invitation.host.bytes + viewer.bytes + words(invitation.expires),
                using: SymmetricKey(data: invitation.token)))
    }
    func consume(_ proof: Data, viewer: Fingerprint) -> Bool {
        consumed.withLock { used in
            guard !used, invitation.valid, viewer != invitation.host,
                HMAC<SHA256>.isValidAuthenticationCode(
                    proof, authenticating: invitation.host.bytes + viewer.bytes + words(invitation.expires),
                    using: SymmetricKey(data: invitation.token))
            else { return false }
            used = true
            return true
        }
    }
}
