import Foundation

/// Route hints never authorize a network path. Only a coarse class crosses the wire.
public enum LinkClass: UInt8, Sendable {
    case lan = 0
    case wan = 1
}

public struct PathStatistics: Equatable, Sendable {
    public let link: LinkClass
    public let targetKbps: Int
    public let latestUS, minimumUS, smoothedUS, jitterUS: UInt32
    public private(set) var freshnessDrops: UInt32
    public var measured: Bool { smoothedUS > 0 }
    public var queueUS: UInt32 { smoothedUS - minimumUS }
    /// An elevated RTT is observable. The tunnel's actual route is not.
    public var highRTT: Bool { smoothedUS >= 80_000 }

    public init(
        link: LinkClass, targetKbps: Int = 0, latestUS: UInt32 = 0, minimumUS: UInt32 = 0,
        smoothedUS: UInt32 = 0, jitterUS: UInt32 = 0, freshnessDrops: UInt32 = 0
    ) throws {
        guard targetKbps == 0 || (1000...30_000).contains(targetKbps),
            minimumUS <= smoothedUS, minimumUS <= latestUS,
            max(latestUS, smoothedUS, jitterUS) <= 30_000_000,
            minimumUS > 0 || max(latestUS, smoothedUS, jitterUS) == 0
        else { throw Fault.bounds }
        self.link = link
        self.targetKbps = targetKbps
        self.latestUS = latestUS
        self.minimumUS = minimumUS
        self.smoothedUS = smoothedUS
        self.jitterUS = jitterUS
        self.freshnessDrops = freshnessDrops
    }

    public var wire: Data {
        var b = Bytes()
        b.u8(1)
        b.u8(link.rawValue)
        b.put(UInt16(targetKbps))
        for value in [latestUS, minimumUS, smoothedUS, jitterUS, freshnessDrops] { b.put(value) }
        return b.data
    }
    public init(wire: Data, from role: SessionRole) throws {
        var r = Reader(wire)
        guard try r.read(UInt8.self) == 1, let link = try LinkClass(rawValue: r.read(UInt8.self))
        else { throw Fault.unsupported }
        try self.init(
            link: link, targetKbps: Int(r.read(UInt16.self)), latestUS: r.read(UInt32.self),
            minimumUS: r.read(UInt32.self), smoothedUS: r.read(UInt32.self),
            jitterUS: r.read(UInt32.self), freshnessDrops: r.read(UInt32.self))
        try r.end()
        guard (targetKbps == 0) == (role == .viewer) else { throw Fault.malformed }
    }
    fileprivate func withDrops(_ total: UInt32) -> Self {
        var value = self
        value.freshnessDrops = total
        return value
    }
}

/// Counters sent to the peer are always local. Never reflect a combined total.
public final class PathMeter: @unchecked Sendable {
    private struct State {
        var local: PathStatistics?, peer: PathStatistics?
        var transport: TransportSample?
        var dropped: UInt32 = 0
    }
    private let state = Locked(State())
    public init() {}
    public func drop() { state.withLock { if $0.dropped < .max { $0.dropped += 1 } } }
    public var transport: TransportSample? { state.withLock { $0.transport } }
    public func observe(_ value: TransportSample) { state.withLock { $0.transport = value } }
    public func update(_ value: PathStatistics) { state.withLock { $0.local = value } }
    public func receive(_ peer: PathStatistics) { state.withLock { $0.peer = peer } }
    public var local: PathStatistics? { state.withLock { $0.local?.withDrops($0.dropped) } }
    public var snapshot: PathStatistics? {
        let s = state.snapshot
        var report = s.peer?.targetKbps ?? 0 > 0 ? s.peer : s.local
        // A peer report may be from before migration. Use only its rate
        // and drop count when the local iroh endpoint has a measured path.
        if s.transport != nil, let local = s.local, local.measured, let rate = report?.targetKbps {
            report = try? PathStatistics(
                link: local.link, targetKbps: rate, latestUS: local.latestUS,
                minimumUS: local.minimumUS, smoothedUS: local.smoothedUS, jitterUS: local.jitterUS)
        }
        return report?.withDrops(UInt32(clamping: UInt64(s.dropped) + UInt64(s.peer?.freshnessDrops ?? 0)))
    }
}

extension Trace {
    public func dropForFreshness(_ role: SessionRole) {
        features.pipeline.drop()
        features.path.drop()
        metrics?.drop(role)
        mark(.freshnessDrop)
    }
    /// Typed, count-only records. No endpoint, text, credential or raw payload.
    public func recordPath() {
        guard let p = features.path.snapshot else { return }
        let time = Mono.ns
        mark(.linkClass, count: Int(p.link.rawValue), at: time)
        if p.targetKbps > 0 { mark(.targetKbps, count: p.targetKbps, at: time) }
        mark(.freshnessTotal, count: Int(p.freshnessDrops), at: time)
        guard p.measured else { return }
        for (stage, value) in [
            (Stage.rttUS, p.latestUS), (.minRTTUS, p.minimumUS), (.srttUS, p.smoothedUS),
            (.jitterUS, p.jitterUS), (.queueDelayUS, p.queueUS),
        ] {
            mark(stage, count: Int(value), at: time)
        }
        mark(.highRTT, count: p.highRTT ? 1 : 0, at: time)
    }
}
