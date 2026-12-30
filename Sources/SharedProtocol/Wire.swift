import Foundation

public struct Bytes {
    public private(set) var data = Data()
    public init() {}
    public mutating func u8(_ v: UInt8) { data.append(v) }
    public mutating func put<T: FixedWidthInteger>(_ value: T) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
    public mutating func append(_ bytes: Data) { data.append(bytes) }
    public mutating func bit(_ value: Bool) { u8(value ? 1 : 0) }
}
public struct Reader {
    private var data: Data
    private var offset: Int
    public var left: Int { data.endIndex - offset }
    public init(_ data: Data) {
        self.data = data
        offset = data.startIndex
    }
    public mutating func read<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
        let n = MemoryLayout<T>.size
        guard left >= n else { throw Fault.malformed }
        defer { offset += n }
        return data.withUnsafeBytes {
            T(bigEndian: $0.loadUnaligned(fromByteOffset: offset - data.startIndex, as: T.self))
        }
    }
    public mutating func bit() throws -> Bool {
        let b = try read(UInt8.self)
        guard b <= 1 else { throw Fault.bounds }
        return b == 1
    }
    public mutating func take(_ n: Int) throws -> Data {
        guard n >= 0, n <= left else { throw Fault.bounds }
        defer { offset += n }
        return data.subdata(in: offset..<offset + n)
    }
    public func end() throws { guard left == 0 else { throw Fault.malformed } }
}

public enum Kind: UInt8, CaseIterable {
    case hello = 1
    case view = 2
    case config = 3
    case picture = 4
    case ack = 5
    case probe = 6
    case echo = 7
    case refresh = 8
    case close = 9
    case grant = 10
    case challenge = 11
    case heartbeat = 12
    case input = 13
    case motion = 14
    case release = 15
    case revoke = 16
    case geometry = 17
    case metricsProbe = 18
    case metricsEcho = 19
    case timedPicture = 20
    case accepted = 21
    case audioJoin = 22
    case opus = 23
    case featureStats = 24
    case textConsent = 25
    case textPayload = 26
    case pathStats = 27
    case feedbackJoin = 28
    case sharing = 29
    case endSharing = 30
    case audioStats = 31
    case displayInventory = 32
    case selectDisplay = 33
    case displaySwitched = 34
    case selectQuality = 35
    case qualityStatus = 36
    case pictureReady = 37
    case viewerInput = 38
    case pipeline = 39
    case cursor = 40
    case pausedGrant = 41
    public var range: ClosedRange<Int> {
        switch self {
        case .displayInventory: return 16...481
        case .selectQuality: return 1...1
        case .qualityStatus: return 11...11
        case .pictureReady: return 0...0
        case .viewerInput: return 17...17
        case .pipeline: return 19...19
        case .cursor, .pausedGrant: return 16...16
        case .selectDisplay: return 4...4
        case .displaySwitched: return 10...10
        case .hello: return 2...2
        case .accepted: return 14...14
        case .pathStats: return 24...24
        case .feedbackJoin, .endSharing: return 0...0
        case .sharing: return 8...8
        case .audioStats: return AudioStatistics.size...AudioStatistics.size
        case .featureStats: return 36...36
        case .textConsent: return 8...8
        case .textPayload: return 17...(16 + TextPolicy.maximum)
        case .audioJoin: return 0...0
        case .opus: return 9...(8 + OpusPacket.maximumBytes)
        case .view, .geometry: return 12...12
        case .config: return 16...12320
        case .picture: return 14...(AccessUnit.maxSize + 9)
        case .ack: return 1...1
        case .probe, .challenge, .heartbeat, .revoke: return 8...8
        case .echo: return 24...24
        case .metricsProbe: return 26...26
        case .metricsEcho: return 42...42
        case .timedPicture: return 22...(AccessUnit.maxSize + 17)
        case .grant: return 16...16
        case .input, .motion: return 17...1043
        case .refresh, .close, .release: return 0...0
        }
    }
    public var usesFeedback: Bool {
        switch self {
        case .viewerInput, .pipeline, .cursor, .pausedGrant, .selectQuality, .pictureReady, .displayInventory, .selectDisplay, .displaySwitched, .grant, .challenge, .heartbeat, .input, .motion, .release, .revoke,
            .probe, .echo, .metricsProbe, .metricsEcho, .pathStats, .featureStats, .audioStats, .endSharing:
            return true
        default: return false
        }
    }
    public var fromClient: Bool {
        switch self {
        case .viewerInput, .pipeline, .selectQuality, .pictureReady, .selectDisplay, .sharing, .audioStats, .pathStats, .feedbackJoin, .textConsent, .textPayload, .hello, .audioJoin,
            .featureStats, .ack, .probe,
            .metricsProbe, .refresh,
            .close, .heartbeat, .input, .motion, .release:
            return true
        default: return false
        }
    }
    public var fromHost: Bool {
        self == .pipeline || self == .sharing || self == .audioStats || self == .pathStats || self == .feedbackJoin || self == .close
            || self == .featureStats || self == .textConsent
            || self == .textPayload || !fromClient
    }
}
public struct Packet: Equatable {
    public static let header = 28, magic: UInt32 = 0x4e56_5731
    public let kind: Kind, session: UInt64, id: UInt64, body: Data
    public init(_ kind: Kind, session: UInt64, id: UInt64, body: Data = Data()) throws {
        guard session > 0, id > 0, kind.range.contains(body.count) else { throw Fault.bounds }
        switch kind {
        case .hello, .view, .accepted, .audioJoin, .feedbackJoin, .sharing, .endSharing:
            guard id == 1 else { throw Fault.malformed }
        case .probe, .echo, .metricsProbe, .metricsEcho:
            var clock = Reader(body)
            guard try clock.read(UInt64.self) == id else { throw Fault.malformed }
        default: break
        }
        self.kind = kind
        self.session = session
        self.id = id
        self.body = body
    }
    public var encoded: Data {
        var w = Bytes()
        w.put(Self.magic)
        w.u8(1)
        w.u8(kind.rawValue)
        w.put(UInt16(0))
        w.put(session)
        w.put(id)
        w.put(UInt32(body.count))
        w.append(body)
        return w.data
    }
    public static func parseHeader(_ header: Data) throws -> (Kind, UInt64, UInt64, Int) {
        var r = Reader(header)
        guard try r.read(UInt32.self) == magic, try r.read(UInt8.self) == 1,
            let kind = try Kind(rawValue: r.read(UInt8.self)), try r.read(UInt16.self) == 0
        else { throw Fault.malformed }
        let s = try r.read(UInt64.self)
        let id = try r.read(UInt64.self)
        let size = Int(try r.read(UInt32.self))
        guard s > 0, id > 0, kind.range.contains(size) else { throw Fault.bounds }
        try r.end()
        return (kind, s, id, size)
    }
}
public struct Framer {
    private var pending = Data()
    private var head: (Kind, UInt64, UInt64, Int)?
    private let audioOnly: Bool?
    private let feedbackOnly: Bool
    public var retained: Int { pending.count }
    public init(audioOnly: Bool? = nil, feedbackOnly: Bool = false) {
        self.audioOnly = audioOnly
        self.feedbackOnly = feedbackOnly
    }
    public mutating func push(_ segment: Data) throws -> [Packet] {
        guard segment.count <= 65536 else { throw Fault.bounds }
        pending.append(segment)
        var ready = [Packet]()
        while true {
            if head == nil {
                guard pending.count >= Packet.header else { break }
                head = try Packet.parseHeader(pending.prefix(Packet.header))
                if let audioOnly, let kind = head?.0, (kind == .audioJoin || kind == .opus) != audioOnly {
                    throw Fault.unauthorized
                }
                if let kind = head?.0 {
                    if feedbackOnly && !kind.usesFeedback && kind != .feedbackJoin { throw Fault.unauthorized }
                    if audioOnly != nil && !feedbackOnly && kind == .feedbackJoin { throw Fault.unauthorized }
                }
                pending.removeFirst(Packet.header)
            }
            guard let (kind, s, id, length) = head, pending.count >= length else { break }
            ready.append(try Packet(kind, session: s, id: id, body: Data(pending.prefix(length))))
            pending.removeFirst(length)
            head = nil
        }
        if pending.isEmpty { pending = Data() }
        return ready
    }
    public func finish() throws { guard head == nil, pending.isEmpty else { throw Fault.malformed } }
}
public struct Capabilities: OptionSet, Sendable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    public static let h264 = Self(rawValue: 1), hevc = Self(rawValue: 2), fullRange = Self(rawValue: 4),
        bt709 = Self(rawValue: 8)
    public static let interaction = Self(rawValue: 16)
    public static let metrics = Self(rawValue: 32)
    public static let overlayDirectConnect = Self(rawValue: 1 << 6)
    public static let audioOpusV1 = Self(rawValue: 1 << 7)
    public static let clipboardTextV1 = Self(rawValue: 1 << 8)
    public static let staticTextRefineV1 = Self(rawValue: 1 << 9)
    public static let idlePowerSaveV1 = Self(rawValue: 1 << 10)
    public static let pathStatsV1 = Self(rawValue: 1 << 11)
    public static let feedbackStreamV1 = Self(rawValue: 1 << 12)
    /// Present in a viewer offer only for a private overlay destination.
    public static let viaOverlay = Self(rawValue: 1 << 13)
    /// Optional sharing lifetime and audio counters. Never confers input or clipboard consent.
    public static let sessionStateV1 = Self(rawValue: 1 << 14)
    public static let multiDisplay = Self(rawValue: 1 << 15)
    public var exchangesAudioStatus: Bool { contains([.sessionStateV1, .audioOpusV1]) }
    public static let legacy: Self = [.phone, .metrics]
    public static let extensionsV2: Self = [
        .overlayDirectConnect, .audioOpusV1, .clipboardTextV1, .staticTextRefineV1, .idlePowerSaveV1,
        .pathStatsV1, .feedbackStreamV1, .sessionStateV1, .multiDisplay,
    ]
    public var exchangesStatistics: Bool {
        !isDisjoint(with: [.audioOpusV1, .staticTextRefineV1, .idlePowerSaveV1])
    }
    public static let known: Self = [.legacy, .extensionsV2, .viaOverlay]
    public static let viewer: Self = [.h264, .hevc, .fullRange, .bt709]
    public static let phone: Self = [.viewer, .interaction]
    public var wire: Data {
        var b = Bytes()
        b.put(rawValue)
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        rawValue = try r.read(UInt16.self) & Self.known.rawValue
        try r.end()
        guard contains(.bt709), contains(.h264) else { throw Fault.unsupported }
    }
    public func supports(_ spec: VideoSpec) -> Bool {
        contains(spec.preset.hevc ? .hevc : .h264) && contains(.bt709) && (!spec.fullRange || contains(.fullRange))
    }
}
public struct Geometry: Equatable {
    public let generation: UInt64, width: Int, height: Int
    public init(_ generation: UInt64, width: Int, height: Int) throws {
        guard generation > 0, PixelSize.validVideo(width, height)
        else { throw Fault.bounds }
        self.generation = generation
        self.width = width
        self.height = height
    }
    public var wire: Data {
        var b = Bytes()
        b.put(generation)
        b.put(UInt16(width))
        b.put(UInt16(height))
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        try self.init(r.read(UInt64.self), width: Int(r.read(UInt16.self)), height: Int(r.read(UInt16.self)))
        try r.end()
    }
}
extension VideoConfig {
    public var wire: Data {
        var b = Bytes()
        b.u8(1)
        b.u8(UInt8(MediaPreset.allCases.firstIndex(of: spec.preset)!))
        b.put(UInt16(spec.width))
        b.put(UInt16(spec.height))
        b.u8(UInt8(spec.fps))
        b.u8(UInt8(spec.mbps))
        b.bit(spec.fullRange)
        b.u8(1)  // SDR, matrix, transfer and primaries BT.709
        for set in parameterSets {
            b.put(UInt16(set.count))
            b.append(set)
        }
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        guard try r.read(UInt8.self) == 1 else { throw Fault.unsupported }
        let index = Int(try r.read(UInt8.self))
        guard MediaPreset.allCases.indices.contains(index) else { throw Fault.bounds }
        let preset = MediaPreset.allCases[index]
        let spec = try VideoSpec(
            width: Int(r.read(UInt16.self)), height: Int(r.read(UInt16.self)),
            fps: Int(r.read(UInt8.self)), mbps: Int(r.read(UInt8.self)), preset: preset, fullRange: r.bit())
        guard try r.read(UInt8.self) == 1 else { throw Fault.unsupported }
        var sets = [Data]()
        for _ in 0..<(preset.hevc ? 3 : 2) {
            let n = Int(try r.read(UInt16.self))
            guard n <= 4096 else { throw Fault.bounds }
            sets.append(try r.take(n))
        }
        try r.end()
        try self.init(spec: spec, parameterSets: sets)
    }
}
extension AccessUnit {
    public func payload(sequence: UInt64, sourceNS: UInt64? = nil) -> Data {
        var w = Bytes()
        if let sourceNS { w.put(sourceNS) }
        w.put(sequence)
        w.bit(sync)
        w.append(bytes)
        return w.data
    }
    public static func unpack(_ packet: Packet, hevc: Bool) throws -> (sequence: UInt64, unit: AccessUnit) {
        guard packet.kind == .picture else { throw Fault.format }
        let parsed = try unpackVideo(packet, hevc: hevc)
        return (parsed.sequence, parsed.unit)
    }
    public static func unpackVideo(_ packet: Packet, hevc: Bool) throws -> (
        sequence: UInt64, unit: AccessUnit, sourceNS: UInt64?
    ) {
        guard packet.kind == .picture || packet.kind == .timedPicture else { throw Fault.format }
        var reader = Reader(packet.body)
        let sourceNS = packet.kind == .timedPicture ? try reader.read(UInt64.self) : nil
        guard sourceNS != 0 else { throw Fault.bounds }
        let sequence = try reader.read(UInt64.self)
        let sync = try reader.bit()
        guard sequence > 0 else { throw Fault.bounds }
        return try (
            sequence, AccessUnit(id: packet.id, sync: sync, bytes: reader.take(reader.left), hevc: hevc), sourceNS
        )
    }
}
public struct ClockSample {
    public let rttNS: Double, offsetNS: Double
    public init(_ t1: UInt64, _ t2: UInt64, _ t3: UInt64, _ t4: UInt64) throws {
        guard t1 <= t4, t2 <= t3, t4 - t1 >= t3 - t2, t4 - t1 <= 30_000_000_000 else { throw Fault.bounds }
        rttNS = Double((t4 - t1) - (t3 - t2))
        offsetNS = ((Double(t2) - Double(t1)) + (Double(t3) - Double(t4))) / 2
    }
}
public func words(_ fields: UInt64...) -> Data {
    var w = Bytes()
    for n in fields { w.put(n) }
    return w.data
}
public func nonce() -> UInt64 { UInt64.random(in: 1...UInt64.max) }

extension Packet {
    /// Motion prefix is grant, geometry generation and action. Never coalesce
    /// across action kinds, authorizations, sessions or a reliable transition.
    public func canReplaceMotion(_ older: Packet) -> Bool {
        guard kind == .motion, older.kind == .motion, older.session == session, older.id < id,
            body.count == older.body.count, body.prefix(17) == older.body.prefix(17)
        else { return false }
        switch body[body.startIndex + 16] {
        case 4: return body.count == 25
        case 5, 6: return body.count == 33
        default: return false
        }
    }
}
