import Foundation

/// Offered in the opaque ID of a valid feature report. Pre-extension peers
/// process the ordinary report and never see an unfamiliar message kind.
public struct PipelineSample: Equatable, Sendable {
    /// Trackpad v1 rides the first ordinary pipeline echo. A pre-v1 peer
    /// still receives an unmodified hello, pipeline offer and sample body.
    public static let trackpadOffer: UInt64 = 0x4e56_5041_4401_0000
    public static let macTrackpadReply = trackpadOffer | 1
    public static func trackpadPlatform(reply: UInt64) -> String? {
        switch reply {
        case macTrackpadReply: "macos"
        case trackpadOffer | 2: "windows"
        case trackpadOffer | 3: "linux"
        default: nil
        }
    }
    public static let offer: UInt64 = 0x4e56_5049_5045_0100
    /// Reply-only bit in the opaque ID. The viewer offer and sample stay unchanged.
    public static let middleButtonReply: UInt64 = offer | 2
    public static func supportsMiddleButton(reply: UInt64) -> Bool { reply & ~UInt64(1) == middleButtonReply }
    public let datagrams: Bool
    public let queue: Int, codecUS: Int, stale: Int, fps: Int, kbps: Int, pointerHz: Int
    public init(datagrams: Bool, queue: Int, codecUS: Int, stale: Int, fps: Int, kbps: Int, pointerHz: Int) {
        self.datagrams = datagrams
        precondition((0...2).contains(queue))
        self.queue = queue
        self.codecUS = min(5_000_000, max(0, codecUS))
        self.stale = Int(UInt32(clamping: stale))
        self.fps = min(240, max(0, fps))
        self.kbps = min(1_000_000, max(0, kbps))
        self.pointerHz = min(1000, max(0, pointerHz))
    }
    public var wire: Data {
        var b = Bytes()
        b.u8(1)
        b.bit(datagrams)
        b.u8(UInt8(queue))
        b.put(UInt32(codecUS))
        b.put(UInt32(stale))
        b.put(UInt16(fps))
        b.put(UInt32(kbps))
        b.put(UInt16(pointerHz))
        return b.data
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        guard try r.read(UInt8.self) == 1 else { throw Fault.unsupported }
        datagrams = try r.bit()
        queue = Int(try r.read(UInt8.self))
        codecUS = Int(try r.read(UInt32.self))
        stale = Int(try r.read(UInt32.self))
        fps = Int(try r.read(UInt16.self))
        kbps = Int(try r.read(UInt32.self))
        pointerHz = Int(try r.read(UInt16.self))
        try r.end()
        guard queue <= 2, codecUS <= 5_000_000, fps <= 240, kbps <= 1_000_000, pointerHz <= 1000
        else { throw Fault.bounds }
    }
}

/// Only counts and local-clock durations. Keep one second of activity in
/// bounded buckets, retaining the last stage time for a still desktop.
public final class PipelineMeter: @unchecked Sendable {
    private struct Bucket {
        let tick: UInt64
        var codecUS = 0, frames = 0, pointers = 0
    }
    private struct State {
        var recent: [Bucket] = []
        var lastUS = 0, stale = 0, queue = 0
        var datagrams = false
        var peer: PipelineSample?
    }
    private let state = Locked(State())
    public init() {}
    public var peer: PipelineSample? { state.snapshot.peer }
    public var datagrams: Bool { state.snapshot.datagrams }
    public func lane(_ enabled: Bool) { state.withLock { $0.datagrams = enabled } }
    public func receive(_ peer: PipelineSample) { state.withLock { $0.peer = peer } }
    public func queue(_ count: Int) {
        precondition((0...2).contains(count))
        state.withLock { $0.queue = count }
    }
    public func drop() { state.withLock { $0.stale += 1 } }
    public func pointer(at now: UInt64 = Mono.ns) { observe(nil, now) }
    public func frame(since start: UInt64, at now: UInt64 = Mono.ns) {
        guard now >= start else { return }
        observe(Int(min(5_000_000, max(1, (now - start) / 1_000))), now)
    }
    private func observe(_ us: Int?, _ now: UInt64) {
        state.withLock { s in
            let tick = max(now / 50_000_000, s.recent.last?.tick ?? 0)
            if s.recent.last?.tick != tick {
                if s.recent.count == 20 { s.recent.removeFirst() }
                s.recent.append(Bucket(tick: tick))
            }
            let i = s.recent.count - 1
            if let us {
                s.lastUS = us
                s.recent[i].codecUS += us
                s.recent[i].frames += 1
            } else { s.recent[i].pointers += 1 }
        }
    }
    public func local(kbps: Int = 0, at now: UInt64 = Mono.ns) -> PipelineSample {
        let s = state.snapshot
        var frames = 0, time = 0, pointers = 0
        for b in s.recent where b.tick + 20 > now / 50_000_000 {
            frames += b.frames
            time += b.codecUS
            pointers += b.pointers
        }
        return PipelineSample(datagrams: s.datagrams, queue: s.queue, codecUS: frames == 0 ? s.lastUS : time / frames,
                              stale: s.stale, fps: frames, kbps: kbps, pointerHz: pointers)
    }
}

/// The authenticated connection scopes the session. The random, single-use
/// grant additionally scopes geometry. Never carry buttons, text or scroll.
public struct PointerMove: Equatable, Sendable {
    public static let length = 25
    public let grant: UInt64, sequence: UInt32, barrier: UInt32
    public let absolute: Bool, x: Int32, y: Int32
    public init(grant: UInt64, sequence: UInt32, barrier: UInt32, absolute: Bool, x: Int32, y: Int32) throws {
        guard grant != 0, sequence > barrier, !absolute || ((0...1_000_000).contains(x) && (0...1_000_000).contains(y))
        else { throw Fault.bounds }
        self.grant = grant
        self.sequence = sequence
        self.barrier = barrier
        self.absolute = absolute
        self.x = x
        self.y = y
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        let tag = try r.read(UInt8.self)
        guard tag == 4 || tag == 5 else { throw Fault.malformed }
        try self.init(grant: r.read(UInt64.self), sequence: r.read(UInt32.self), barrier: r.read(UInt32.self),
                      absolute: tag == 4, x: r.read(Int32.self), y: r.read(Int32.self))
        try r.end()
    }
    public init?(packet: Packet, barrier: UInt64) {
        guard packet.kind == .motion, let seq = UInt32(exactly: packet.id),
              let fence = UInt32(exactly: barrier) else { return nil }
        var r = Reader(packet.body)
        do {
            let grant = try r.read(UInt64.self)
            guard try r.read(UInt64.self) != 0 else { return nil }
            let kind = try r.read(UInt8.self)
            guard kind == 4 || kind == 5 else { return nil }
            func axis() throws -> Int32 {
                if kind == 4 { return try r.read(Int32.self) }
                guard let value = Int32(exactly: try r.read(Int64.self)) else { throw Fault.bounds }
                return value
            }
            try self.init(grant: grant, sequence: seq, barrier: fence, absolute: kind == 4, x: axis(), y: axis())
            try r.end()
        } catch { return nil }
    }
    public var wire: Data {
        var b = Bytes()
        b.u8(absolute ? 4 : 5)
        b.put(grant)
        b.put(sequence)
        b.put(barrier)
        b.put(x)
        b.put(y)
        return b.data
    }
    public func motion(session: UInt64, geometry: UInt64) throws -> Packet {
        var b = Bytes()
        b.put(grant)
        b.put(geometry)
        b.u8(absolute ? 4 : 5)
        if absolute {
            b.put(x)
            b.put(y)
        } else {
            b.put(Int64(x))
            b.put(Int64(y))
        }
        return try Packet(.motion, session: session, id: UInt64(sequence), body: b.data)
    }
}

/// Cursor position is transient. Neither position nor the scoped grant is
/// recorded in metrics, persistent state or exported reports.
public struct CursorSample: Equatable, Sendable {
    public let x, y: Double
    public let width, height: Int
    public let through: UInt32
    public init(x: Double, y: Double, width: Int, height: Int, through: UInt32) throws {
        guard (0...1).contains(x), (0...1).contains(y), (1...16384).contains(width), (1...16384).contains(height)
        else { throw Fault.bounds }
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.through = through
    }
    public init(wire: Data) throws {
        var r = Reader(wire)
        try self.init(x: Double(r.read(UInt32.self)) / 1e6, y: Double(r.read(UInt32.self)) / 1e6,
                      width: Int(r.read(UInt16.self)), height: Int(r.read(UInt16.self)), through: r.read(UInt32.self))
        try r.end()
    }
    public var wire: Data {
        var b = Bytes()
        b.put(UInt32((x * 1e6).rounded()))
        b.put(UInt32((y * 1e6).rounded()))
        b.put(UInt16(width))
        b.put(UInt16(height))
        b.put(through)
        return b.data
    }
}

/// No identifiers, viewport coordinates or raw events in a report.
public struct PipelineReadings: Sendable {
    public let host, viewer: PipelineSample?
    public var stale: Int { (host?.stale ?? 0) + (viewer?.stale ?? 0) }
    public var datagrams: Bool { host?.datagrams == true && viewer?.datagrams == true }
    public var pointerHz: Int { viewer?.pointerHz ?? host?.pointerHz ?? 0 }
    public var lines: [String] {
        func ms(_ value: Int?) -> String {
            guard let value, value > 0 else { return "—" }
            return String(format: "%.1f ms", locale: Locale(identifier: "en_US_POSIX"), Double(value) / 1000)
        }
        let rate = viewer ?? host
        let mbps = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), Double(rate?.kbps ?? 0) / 1000)
        let queue = host.map { String($0.queue) } ?? "—"
        let lane = datagrams ? "Datagram" : "Stream"
        return [
            "Encode \(ms(host?.codecUS)) · Decode \(ms(viewer?.codecUS))",
            "Send queue \(queue) \(host?.queue == 1 ? "frame" : "frames") · Stale \(stale)",
            "\(host?.fps ?? rate?.fps ?? 0) fps · \(mbps) Mbps · \(lane) \(pointerHz) Hz",
        ]
    }
}
extension FeatureMeter {
    public func readings(for role: SessionRole, at now: UInt64 = Mono.ns) -> PipelineReadings {
        let local = pipeline.local(kbps: videoKbps(at: now) ?? 0, at: now)
        let peer = pipeline.peer
        return PipelineReadings(host: role == .host ? local : peer, viewer: role == .viewer ? local : peer)
    }
}
