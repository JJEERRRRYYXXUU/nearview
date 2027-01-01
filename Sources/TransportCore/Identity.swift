import CryptoKit
import Foundation
import Security
import SharedProtocol

/// The owner compares both fingerprints out of band. This is a pin, never a password.
public struct Fingerprint: Equatable, Sendable {
    let bytes: Data
    public init(certificate: SecCertificate) {
        bytes = Data(SHA256.hash(data: SecCertificateCopyData(certificate) as Data).prefix(16))
    }
    public init(_ text: String) throws {
        let compact = text.filter { !$0.isWhitespace && $0 != "-" }
        guard compact.utf8.count == 32, compact.count == 32, compact.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw Fault.format
        }
        var data = Data()
        for i in stride(from: 0, to: 32, by: 2) {
            guard let byte = UInt8(compact.dropFirst(i).prefix(2), radix: 16) else { throw Fault.format }
            data.append(byte)
        }
        bytes = data
    }
    public var display: String {
        bytes.enumerated().map { i, b in (i > 0 && i % 2 == 0 ? " " : "") + String(format: "%02X", b) }.joined()
    }
    func matches(_ cert: SecCertificate) -> Bool {
        guard self == Self(certificate: cert) else { return false }
        if #available(macOS 15, iOS 18, *) {
            guard let begin = SecCertificateCopyNotValidBeforeDate(cert),
                let end = SecCertificateCopyNotValidAfterDate(cert),
                (begin as Date) <= Date(), (end as Date) > Date()
            else { return false }
        }
        var evaluation: SecTrust?
        guard SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &evaluation) == errSecSuccess,
            let trust = evaluation,
            SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
            SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
            SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess
        else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }
}

public struct DeviceIdentity {
    let value: SecIdentity
    public let pin: Fingerprint
    private init(key: SecKey, der: Data) throws {
        guard let cert = SecCertificateCreateWithData(nil, der as CFData),
            let identity = SecIdentityCreate(nil, cert, key)
        else { throw Fault.format }
        value = identity
        pin = Fingerprint(certificate: cert)
        guard pin.matches(cert) else { throw Fault.unauthorized }
    }
    private static func makeKey() throws -> SecKey {
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil) else { throw Fault.hardware }
        return key
    }
    fileprivate static func restore(_ record: Data) throws -> Self {
        var r = Reader(record)
        let n = Int(try r.read(UInt16.self))
        guard n == 97 else { throw Fault.format }
        let material = try r.take(n)
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits: 256,
        ]
        guard let key = SecKeyCreateWithData(material as CFData, attrs as CFDictionary, nil) else {
            throw Fault.state
        }
        return try Self(key: key, der: r.take(r.left))
    }
    static func loadOrCreate(_ vault: Enrollment) throws -> Self {
        if let record = try vault.read("identity.v1") {
            return try restore(record)
        }
        guard try !vault.hasViewers(direct: false) else { throw Fault.unauthorized }
        let key = try makeKey()
        let der = try Certificate.issue(key: key)
        let identity = try Self(key: key, der: der)
        guard let material = SecKeyCopyExternalRepresentation(key, nil) as Data?, material.count == 97 else {
            throw Fault.state
        }
        var w = Bytes()
        w.put(UInt16(material.count))
        w.append(material)
        w.append(der)
        try vault.save(w.data, to: "identity.v1")
        return identity
    }
}

/// Application storage is selected by role. The lab supplies its own isolated implementation.
public protocol EnrollmentStore {
    func read(_ name: String) throws -> Data?
    func save(_ data: Data, to name: String) throws
    func delete(_ name: String) throws
    func update(_ data: Data, at name: String) throws
}

private struct KeychainRecords: EnrollmentStore {
    let service: String
    private func query(_ name: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: name,
            kSecAttrSynchronizable: false,
        ]
    }
    func read(_ name: String) throws -> Data? {
        var q = query(name)
        q[kSecReturnData] = true
        q[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let code = SecItemCopyMatching(q as CFDictionary, &result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data else { throw Fault.unauthorized }
        return data
    }
    func save(_ data: Data, to name: String) throws {
        var q = query(name)
        q[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        q[kSecValueData] = data
        // Replacing a pin requires a separate local removal, even if another instance paired first.
        guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw Fault.unauthorized }
    }
    func update(_ data: Data, at name: String) throws {
        let attributes = [kSecValueData: data] as CFDictionary
        guard SecItemUpdate(query(name) as CFDictionary, attributes) == errSecSuccess else { throw Fault.unauthorized }
    }
    func delete(_ name: String) throws {
        let code = SecItemDelete(query(name) as CFDictionary)
        guard code == errSecSuccess || code == errSecItemNotFound else { throw Fault.unauthorized }
    }
}

public struct Enrollment {
    public enum Role: String { case host, mac, phone }
    let store: any EnrollmentStore
    public init(_ role: Role) {
        store = KeychainRecords(service: "local.nearview.v1." + role.rawValue)
    }
    public init(store: any EnrollmentStore) { self.store = store }
    fileprivate func read(_ name: String) throws -> Data? { try store.read(name) }
    fileprivate func save(_ data: Data, to name: String) throws { try store.save(data, to: name) }
    private func delete(_ name: String) throws { try store.delete(name) }
    /// A separate Keychain namespace keeps classic certificate pairings usable.
    public func peerKey(using engine: any PeerEngine) throws -> any PeerSecret {
        var seed = try read("identity.v3") ?? Data()
        let creating = seed.isEmpty
        if creating {
            // A partial Keychain restore must never rotate a trusted endpoint.
            guard try read("peer.v3") == nil, try read("identity.v3") == nil, try !hasViewers(direct: true) else { throw Fault.unauthorized }
            seed = engine.generate()
        }
        defer { seed.resetBytes(in: 0..<seed.count) }
        let key = try engine.restore(seed)
        if creating { try save(seed, to: "identity.v3") }
        return key
    }
    public func savedTarget(using engine: any PeerEngine) throws -> PeerTarget? {
        guard let data = try read("peer.v3") else { return nil }
        guard let value = String(data: data, encoding: .utf8) else { throw Fault.format }
        return try engine.target(value)
    }
    public func pair(_ peer: PeerTarget, using engine: any PeerEngine) throws {
        guard try engine.target(peer.record) == peer else { throw Fault.unauthorized }
        try save(Data(peer.record.utf8), to: "peer.v3")
    }
    /// A new invitation from the same computer may refresh its routing
    /// hints. A different pinned identity still requires explicit removal.
    public func refreshTarget(_ peer: PeerTarget, replacing old: PeerTarget, using engine: any PeerEngine) throws {
        guard old.pin == peer.pin, try savedTarget(using: engine) == old,
              try engine.target(peer.record) == peer else { throw Fault.unauthorized }
        if old != peer { try store.update(Data(peer.record.utf8), at: "peer.v3") }
    }
    public func forgetTarget() throws {
        try delete("peer.v3")
        try delete("card.v3")
    }
    public func relayPolicy() throws -> String? {
        guard let data = try read("policy.v3") else { return nil }
        guard let policy = String(data: data, encoding: .utf8) else { throw Fault.format }
        return policy
    }
    public func rememberPolicy(_ policy: String) throws {
        let current = try relayPolicy()
        guard current != policy else { return }
        let data = Data(policy.utf8)
        if current == nil {
            try save(data, to: "policy.v3")
        } else {
            // A failed update must not change Direct only back to Auto.
            try store.update(data, at: "policy.v3")
        }
    }
    public func resetPeerKey() throws {
        try delete("policy.v3")
        try forgetTarget()
        try delete("identity.v3")
    }
    public func identity() throws -> DeviceIdentity { try DeviceIdentity.loadOrCreate(self) }
    /// Evaluating the saved certificate can block on Security.framework.
    /// Only immutable bytes cross queues. Recheck the record before use.
    public func returningIdentity() async throws -> DeviceIdentity {
        guard let record = try read("identity.v1") else { return try identity() }
        let local = try await Task.detached(priority: .userInitiated) {
            try DeviceIdentity.restore(record)
        }.value
        guard try read("identity.v1") == record else { throw Fault.state }
        return local
    }
    public func savedPeer() throws -> Fingerprint? {
        guard let data = try read("peer.v1") else { return nil }
        guard let text = String(data: data, encoding: .utf8) else { throw Fault.format }
        return try Fingerprint(text)
    }
    public func pair(_ pin: Fingerprint) throws { try save(Data(pin.display.utf8), to: "peer.v1") }
    public func forget() throws {
        try delete("peer.v1")
        try delete("card.v1")
    }

    /// Local display metadata is never an enrollment credential. Each role
    /// and pairing mode has a separate, non-synchronizing Keychain record.
    public func card(for pin: Fingerprint, direct: Bool) throws -> SavedPeerCard? {
        guard let bytes = try read(direct ? "card.v3" : "card.v1"), bytes.count <= 2048 else { return nil }
        let card = try JSONDecoder().decode(SavedPeerCard.self, from: bytes)
        return card.matches(pin, direct: direct) ? card : nil
    }
    public func saveCard(_ card: SavedPeerCard, for pin: Fingerprint, direct: Bool,
                         using engine: (any PeerEngine)? = nil) throws {
        guard card.matches(pin, direct: direct) else { throw Fault.format }
        // A stale window cannot restore metadata after another instance
        // removed the device or approved a replacement.
        if direct {
            guard let engine, try savedTarget(using: engine)?.pin == pin else { throw Fault.unauthorized }
        } else {
            guard try savedPeer() == pin else { throw Fault.unauthorized }
        }
        let key = direct ? "card.v3" : "card.v1"
        let data = try JSONEncoder().encode(card)
        guard data.count <= 2048 else { throw Fault.bounds }
        if try read(key) == nil { try save(data, to: key) }
        else { try store.update(data, at: key) }
    }
    /// Exposed only after a local identity error and explicit confirmation.
    /// Remove the old enrollment before replacing any key material.
    public func resetLocalIdentity() throws {
        try forget()
        try delete("identity.v1")
    }
}

/// Fixed X.509 v3 leaf template. Security.framework generates keys, signs,
/// parses and validates certificates. There is no ASN.1 parser or TLS implementation here.
private enum Certificate {
    static func field(_ tag: UInt8, _ value: Data) -> Data {
        let n = value.count
        precondition(n < 65536)
        let length: Data =
            n < 128
            ? Data([UInt8(n)]) : (n < 256 ? Data([0x81, UInt8(n)]) : Data([0x82, UInt8(n >> 8), UInt8(n & 255)]))
        return Data([tag]) + length + value
    }
    static func seq(_ content: Data) -> Data { field(0x30, content) }
    static func issue(key: SecKey) throws -> Data {
        guard let pub = SecKeyCopyPublicKey(key), let point = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
            point.count == 65
        else { throw Fault.hardware }
        let serial = Data([1]) + words(nonce(), nonce())
        let signature = seq(Data([0x06, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02]))
        let name = seq(field(0x31, seq(Data([0x06, 3, 0x55, 4, 3]) + field(0x0c, Data("Nearview".utf8)))))
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.dateFormat = "yyMMddHHmmss'Z'"
        func utc(_ offset: TimeInterval) -> Data {
            field(0x17, Data(date.string(from: Date(timeIntervalSinceNow: offset)).utf8))
        }
        let validity = seq(utc(-600) + utc(365 * 86400))
        let curve = seq(Data([6, 7, 0x2a, 0x86, 0x48, 0xce, 0x3d, 2, 1, 6, 8, 0x2a, 0x86, 0x48, 0xce, 0x3d, 3, 1, 7]))
        let spki = seq(curve + field(3, Data([0]) + point))
        let constraints = seq(Data([6, 3, 0x55, 0x1d, 19, 1, 1, 255]) + field(4, seq(Data())))
        let usage = seq(Data([6, 3, 0x55, 0x1d, 15, 1, 1, 255]) + field(4, field(3, Data([7, 0x80]))))
        let eku = Data([6, 8, 0x2b, 6, 1, 5, 5, 7, 3])
        let auth = seq(Data([6, 3, 0x55, 0x1d, 37]) + field(4, seq(eku + Data([1]) + eku + Data([2]))))
        let extensions = field(0xa3, seq(constraints + usage + auth))
        let header = field(0xa0, Data([2, 1, 2])) + field(2, serial) + signature
        let tbs = seq(header + name + validity + name + spki + extensions)
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, nil) as Data? else {
            throw Fault.state
        }
        return seq(tbs + signature + field(3, Data([0]) + sig))
    }
}
