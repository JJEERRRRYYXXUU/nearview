import Foundation

/// Fixed numeric counters. No device identifiers, action values, text lengths,
/// text hashes, samples, packet contents or free-form strings cross this API.
public struct FeatureStatistics: Equatable, Sendable {
    public private(set) var captured: UInt32 = 0, encoded: UInt32 = 0, decoded: UInt32 = 0
    public private(set) var audioDrops: UInt32 = 0, depthMS: UInt8 = 0
    public private(set) var audioUnavailable = false, idle = false
    public private(set) var refinements: UInt32 = 0, idleEntries: UInt32 = 0
    public private(set) var activeKbps: UInt32?, idleKbps: UInt32?
    public private(set) var transfers: UInt32 = 0
    public var hasAudio: Bool { captured > 0 || decoded > 0 || audioUnavailable }
    public var wire: Data {
        var b = Bytes()
        b.u8(1)
        b.put(captured)
        b.put(encoded)
        b.put(decoded)
        b.put(audioDrops)
        b.u8(depthMS)
        b.bit(audioUnavailable)
        b.bit(idle)
        b.put(refinements)
        b.put(idleEntries)
        b.put(activeKbps ?? UInt32.max)
        b.put(idleKbps ?? UInt32.max)
        return b.data
    }
    public init() {}
    public init(wire: Data) throws {
        var r = Reader(wire)
        guard try r.read(UInt8.self) == 1 else { throw Fault.unsupported }
        captured = try r.read(UInt32.self)
        encoded = try r.read(UInt32.self)
        decoded = try r.read(UInt32.self)
        audioDrops = try r.read(UInt32.self)
        depthMS = try r.read(UInt8.self)
        audioUnavailable = try r.bit()
        idle = try r.bit()
        refinements = try r.read(UInt32.self)
        idleEntries = try r.read(UInt32.self)
        activeKbps = try r.read(UInt32.self)
        idleKbps = try r.read(UInt32.self)
        if activeKbps == .max { activeKbps = nil }
        if idleKbps == .max { idleKbps = nil }
        try r.end()
        guard depthMS <= 60, encoded <= captured, !idle || idleEntries > 0 else { throw Fault.bounds }
    }
    mutating func apply(_ stage: Stage, count: Int) {
        switch stage {
        case .audioCapture: captured &+= 1
        case .audioEncode: encoded &+= 1
        case .audioDecode: decoded &+= 1
        case .audioDepth: depthMS = UInt8(clamping: count)
        case .audioDrop: audioDrops &+= UInt32(clamping: count)
        case .audioUnavailable: audioUnavailable = true
        case .refined: refinements &+= 1
        case .videoIdle:
            idle = true
            idleEntries &+= 1
        case .videoActive: idle = false
        case .textSent, .textReceived: transfers &+= 1
        default: break
        }
    }
    mutating func setRates(active: UInt32?, idle: UInt32?) {
        activeKbps = active
        idleKbps = idle
    }
    func combined(with peer: Self?, as role: SessionRole) -> Self {
        guard let peer else { return self }
        var result = role == .host ? self : peer
        let viewer = role == .viewer ? self : peer
        result.decoded = viewer.decoded
        result.depthMS = viewer.depthMS
        result.audioDrops = UInt32(clamping: UInt64(audioDrops) + UInt64(peer.audioDrops))
        result.audioUnavailable = audioUnavailable || peer.audioUnavailable
        result.transfers = transfers
        return result
    }
}

public final class FeatureMeter: @unchecked Sendable {
    public let pipeline = PipelineMeter()
    public let path = PathMeter()
    public let audio = AudioMeter()
    public let quality = Locked<QualityStatus?>(nil)
    /// Ten short buckets, shared by the HUD and the local report. No packet
    /// identifiers or contents are retained. Quiet desktop traffic decays to 0.
    private let video = Locked([(tick: UInt64, bytes: Int)]())
    public func countVideo(bytes: Int, at now: UInt64 = Mono.ns) {
        guard (1...AccessUnit.maxSize).contains(bytes) else { return }
        let tick = now / 100_000_000
        video.withLock { samples in
            if samples.last?.tick == tick { samples[samples.count - 1].bytes += bytes }
            else {
                if samples.count == 10 { samples.removeFirst() }
                samples.append((tick, bytes))
            }
        }
    }
    public func videoKbps(at now: UInt64 = Mono.ns) -> Int? {
        let tick = now / 100_000_000
        let samples = video.snapshot
        guard !samples.isEmpty else { return nil }
        return samples.reduce(0) { sum, sample in
            sum + (tick >= sample.tick && tick - sample.tick < 10 ? sample.bytes : 0)
        } * 8 / 1000
    }
    private struct Interval {
        var duration: UInt64 = 0, bytes: UInt64 = 0
        var kbps: UInt32? {
            guard duration > 0 else { return nil }
            return UInt32(min(Double(UInt32.max - 1), Double(bytes) * 8_000_000 / Double(duration)))
        }
    }
    private struct State {
        var local = FeatureStatistics(), remote: FeatureStatistics?
        var since: UInt64?, active = Interval(), idle = Interval()
        mutating func advance(_ now: UInt64) {
            guard let since, now >= since else { return }
            if local.idle { idle.duration += now - since } else { active.duration += now - since }
            self.since = now
        }
        mutating func snapshot(at now: UInt64) -> FeatureStatistics {
            advance(now)
            local.setRates(active: active.kbps, idle: idle.kbps)
            return local
        }
    }
    private let state = Locked(State())
    public init() {}
    func observe(_ stage: Stage, count: Int?, time: UInt64) {
        if stage == .videoBytes { countVideo(bytes: count ?? 0, at: time) }
        switch stage {
        case .audioCapture, .audioEncode, .audioDecode, .audioDepth, .audioDrop, .audioUnavailable,
            .refined, .videoActive, .videoIdle, .videoBytes, .videoEnd, .textSent, .textReceived:
            state.withLock { s in
                switch stage {
                case .videoActive, .videoIdle, .videoEnd:
                    s.advance(time)
                    s.since = stage == .videoEnd ? nil : time
                case .videoBytes:
                    if s.local.idle {
                        s.idle.bytes &+= UInt64(clamping: count ?? 0)
                    } else {
                        s.active.bytes &+= UInt64(clamping: count ?? 0)
                    }
                default: break
                }
                s.local.apply(stage, count: count ?? 0)
            }
        default: break
        }
    }
    public func receive(_ peer: FeatureStatistics) { state.withLock { $0.remote = peer } }
    public func local(at now: UInt64 = Mono.ns) -> FeatureStatistics {
        var s = state.snapshot
        return s.snapshot(at: now)
    }
    public func snapshot(for role: SessionRole, at now: UInt64 = Mono.ns) -> FeatureStatistics {
        var s = state.snapshot
        return s.snapshot(at: now).combined(with: s.remote, as: role)
    }
}
