import Foundation
import SharedProtocol

/// No invitation, relay policy, lease or input state belongs to a viewer.
public struct HostViewer: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Codable, Sendable {
        case device = "Device", phone = "iPhone", android = "Android", tablet = "Tablet", computer = "Laptop"
        case ipad = "iPad", androidTablet = "Android tablet", mac = "Mac"
        case windows = "Windows PC", linux = "Linux PC"

        /// The picker can correct a hint. Neither a platform nor a name
        /// participates in the authenticated viewer ID.
        private static let wire: [(kind: Kind, tag: String)] = [
            (.device, "unknown"), (.phone, "iphone"), (.ipad, "ipad"),
            (.android, "android_phone"), (.androidTablet, "android_tablet"),
            (.mac, "mac"), (.windows, "windows"), (.linux, "linux")
        ]
        public var tag: String { Self.wire.first { $0.kind == self }?.tag ?? "unknown" }
        public init(tag: String) { self = Self.wire.first { $0.tag == tag }?.kind ?? .device }
        var wireValue: UInt8 { UInt8(Self.wire.firstIndex { $0.kind == self } ?? 0) }
        init(wireValue: UInt8) {
            self = Int(wireValue) < Self.wire.count ? Self.wire[Int(wireValue)].kind : .device
        }
        fileprivate var legacy: Self {
            switch self {
            case .ipad, .androidTablet: .tablet
            case .mac, .windows, .linux: .computer
            default: self
            }
        }
        public var symbol: String {
            switch self {
            case .device: return "display.2"
            case .phone: return "iphone"
            case .android: return "smartphone"
            case .tablet, .ipad: return "ipad"
            case .androidTablet: return "ipad.landscape"
            case .computer, .mac: return "laptopcomputer"
            case .windows, .linux: return "desktopcomputer"
            }
        }
    }
    public struct ID: Hashable, Sendable {
        public let direct: Bool
        fileprivate let fingerprint: String
    }
    public var id: ID { ID(direct: direct, fingerprint: pin.display) }
    public var direct: Bool { target != nil }
    public let pin: Fingerprint
    public let target: PeerTarget?
    public let pairedAt: Date
    public internal(set) var lastConnected: Date?
    public internal(set) var name: String
    public internal(set) var kind: Kind

    fileprivate init(_ pin: Fingerprint, target: PeerTarget?, name: String, kind: Kind,
                     since: Date = Date(), last: Date? = nil) {
        self.pin = pin
        self.target = target
        self.name = name
        self.kind = kind
        pairedAt = since
        lastConnected = last
    }
}

/// Host-only Keychain record. Keep an empty list after the last removal so
/// interrupted migration or a stale process cannot resurrect a legacy peer.
private struct StoredViewer: Codable {
    let pin: String
    let endpoint: String?
    let pairedAt: Date
    let lastConnected: Date?
    let name: String
    let kind: HostViewer.Kind
    let formFactor: String?

    init(_ viewer: HostViewer) {
        pin = viewer.pin.display
        endpoint = viewer.target?.record
        pairedAt = viewer.pairedAt
        lastConnected = viewer.lastConnected
        name = viewer.name
        // Earlier roster readers can still display the broad icon.
        kind = viewer.kind.legacy
        formFactor = viewer.kind.tag
    }

    func viewer(using engine: (any PeerEngine)?) throws -> HostViewer {
        let fingerprint = try Fingerprint(pin)
        guard fingerprint.display == pin, !name.isEmpty, SavedPeerCard.validName(name) else { throw Fault.format }
        var target: PeerTarget?
        if let endpoint {
            guard let engine else { throw Fault.unsupported }
            let record = try engine.target(endpoint)
            guard record.pin == fingerprint, record.record == endpoint else { throw Fault.unauthorized }
            target = record
        }
        let hint = HostViewer.Kind(tag: formFactor ?? "")
        let restored = hint != .device && hint.legacy == kind ? hint : kind
        return HostViewer(fingerprint, target: target, name: name, kind: restored, since: pairedAt, last: lastConnected)
    }
}

extension Enrollment {
    private static let roster = "viewers.v1"

    private func storedViewers() throws -> [StoredViewer]? {
        guard let record = try store.read(Self.roster) else { return nil }
        return try JSONDecoder().decode([StoredViewer].self, from: record)
    }
    func hasViewers(direct: Bool) throws -> Bool {
        try storedViewers()?.contains(where: { ($0.endpoint != nil) == direct }) == true
    }

    /// Read the old two independent trust slots exactly once. Leave their
    /// original copies available to a rollback until that viewer is removed.
    @MainActor public func hostViewers(using engine: (any PeerEngine)?) throws -> [HostViewer] {
        if let stored = try storedViewers() {
            let viewers = try stored.map { try $0.viewer(using: engine) }
            guard Set(viewers.map(\.id)).count == viewers.count else { throw Fault.unauthorized }
            return viewers
        }
        var viewers = [HostViewer]()
        func migrate(_ pin: Fingerprint, _ target: PeerTarget?) {
            let name = (try? card(for: pin, direct: target != nil)?.name) ?? ""
            let fallback = target == nil ? "Local device" : "Paired device"
            viewers.append(HostViewer(pin, target: target, name: name.isEmpty ? fallback : name, kind: .device))
        }
        if let pin = try savedPeer() { migrate(pin, nil) }
        if try store.read("peer.v3") != nil {
            guard let engine, let target = try savedTarget(using: engine), let policy = try relayPolicy(),
                  engine.valid(policy: policy) else { throw Fault.unauthorized }
            migrate(target.pin, target)
        }
        if !viewers.isEmpty { try writeViewers(viewers) }
        return viewers
    }

    private func writeViewers(_ values: [HostViewer]) throws {
        let encoded = try JSONEncoder().encode(values.map(StoredViewer.init))
        if try store.read(Self.roster) == nil { try store.save(encoded, to: Self.roster) }
        else { try store.update(encoded, at: Self.roster) }
        guard try store.read(Self.roster) == encoded else { throw Fault.unauthorized }
    }

    @MainActor public func addViewer(_ pin: Fingerprint, target: PeerTarget?, kind: HostViewer.Kind,
                                     using engine: (any PeerEngine)?) throws -> [HostViewer] {
        var all = try hostViewers(using: engine)
        if let target {
            guard let engine, target.pin == pin, try engine.target(target.record) == target else {
                throw Fault.unauthorized
            }
        }
        if let match = all.first(where: { $0.direct == (target != nil) && $0.pin == pin }) {
            guard match.target == target else { throw Fault.unauthorized }
            return all
        }
        var name = kind.rawValue
        var index = 1
        while all.contains(where: { $0.name == name }) {
            index += 1
            name = "\(kind.rawValue) \(index)"
        }
        all.append(HostViewer(pin, target: target, name: name, kind: kind))
        try writeViewers(all)
        return all
    }

    @MainActor public func updateViewer(_ viewer: HostViewer, using engine: (any PeerEngine)?,
                                        name: String? = nil, connected: Date? = nil) throws -> [HostViewer] {
        var all = try hostViewers(using: engine)
        guard let i = all.firstIndex(where: { $0.id == viewer.id && $0.target == viewer.target &&
                                               $0.pairedAt == viewer.pairedAt }) else { throw Fault.unauthorized }
        if let name {
            guard !name.isEmpty, SavedPeerCard.validName(name) else { throw Fault.format }
            all[i].name = name
        }
        if let connected { all[i].lastConnected = connected }
        try writeViewers(all)
        return all
    }

    @MainActor public func removeViewer(_ viewer: HostViewer, using engine: (any PeerEngine)?) throws -> [HostViewer] {
        var all = try hostViewers(using: engine)
        guard let index = all.firstIndex(where: { $0.id == viewer.id }) else { return all }
        guard all[index].target == viewer.target, all[index].pairedAt == viewer.pairedAt else { throw Fault.stale }
        if let target = viewer.target, let engine {
            if try savedTarget(using: engine) == target { try forgetTarget() }
        } else if !viewer.direct, try savedPeer() == viewer.pin { try forget() }
        all.remove(at: index)
        try writeViewers(all)
        return all
    }

    @MainActor public func resetViewers(direct: Bool, using engine: (any PeerEngine)?) throws {
        let all = try hostViewers(using: engine)
        try writeViewers(all.filter { $0.direct != direct })
    }
}
