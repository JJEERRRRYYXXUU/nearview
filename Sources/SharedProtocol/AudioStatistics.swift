import Foundation

/// No device names, route identifiers, timestamps, signal samples or levels.
public enum AudioRoute: UInt8, Sendable {
    case unknown, speaker, headphones, bluetooth, external, system
}

/// Two independent local counters. PCM counts are stereo sample frames at 48 kHz.
/// Packet counts count whole Opus access units, including encoded silence.
public struct AudioStatistics: Equatable, Sendable {
    public static let size = 55
    public fileprivate(set) var connected = false
    public fileprivate(set) var running = false
    public fileprivate(set) var muted = false
    public fileprivate(set) var route = AudioRoute.unknown
    public fileprivate(set) var sampleRate: UInt32 = 0
    public fileprivate(set) var nonSilent: UInt64 = 0
    public fileprivate(set) var sent: UInt64 = 0
    public fileprivate(set) var received: UInt64 = 0
    public fileprivate(set) var decoded: UInt64 = 0
    public fileprivate(set) var rendered: UInt64 = 0
    public fileprivate(set) var audible: UInt64 = 0

    public init() {}
    public var wire: Data {
        var w = Bytes()
        w.u8(1)
        w.u8((connected ? 1 : 0) | (running ? 2 : 0) | (muted ? 4 : 0))
        w.u8(route.rawValue)
        w.put(sampleRate)
        for count in [nonSilent, sent, received, decoded, rendered, audible] { w.put(count) }
        return w.data
    }
    public init(wire: Data, from sender: SessionRole) throws {
        var r = Reader(wire)
        guard try r.read(UInt8.self) == 1 else { throw Fault.unsupported }
        let flags = try r.read(UInt8.self)
        guard flags < 8, let output = try AudioRoute(rawValue: r.read(UInt8.self)) else { throw Fault.malformed }
        connected = flags & 1 != 0
        running = flags & 2 != 0
        muted = flags & 4 != 0
        route = output
        sampleRate = try r.read(UInt32.self)
        nonSilent = try r.read(UInt64.self)
        sent = try r.read(UInt64.self)
        received = try r.read(UInt64.self)
        decoded = try r.read(UInt64.self)
        rendered = try r.read(UInt64.self)
        audible = try r.read(UInt64.self)
        try r.end()
        guard !running || connected, sampleRate == 0 || (8_000...768_000).contains(sampleRate),
            decoded.isMultiple(of: UInt64(OpusPacket.frames)),
            decoded / UInt64(OpusPacket.frames) <= received, audible <= rendered, rendered <= decoded
        else { throw Fault.bounds }
        if sender == .host {
            guard !running, !muted, route == .unknown, sampleRate == 0, received == 0, decoded == 0 else {
                throw Fault.malformed
            }
        } else if sent != 0 || nonSilent != 0 {
            throw Fault.malformed
        }
    }
}

/// Report last known values, leaving an unmeasured endpoint absent.
public struct AudioSnapshot: Sendable {
    public let host: AudioStatistics?, viewer: AudioStatistics?
    public var connected: Bool { host?.connected == true && viewer?.connected == true }
}

public final class AudioMeter: @unchecked Sendable {
    private struct State { var local: AudioStatistics?, peer: AudioStatistics? }
    private let state = Locked(State())
    public init() {}
    private func update(_ body: (inout AudioStatistics) -> Void) {
        state.withLock { s in
            var v = s.local ?? AudioStatistics()
            body(&v)
            s.local = v
        }
    }
    public func connected(_ ready: Bool) {
        update {
            $0.connected = ready
            if !ready { $0.running = false }
        }
    }
    public func capture(nonSilent: Int) { update { $0.nonSilent &+= UInt64(clamping: nonSilent) } }
    public func sent() { update { $0.sent &+= 1 } }
    public func received() { update { $0.received &+= 1 } }
    public func decoded() { update { $0.decoded &+= UInt64(OpusPacket.frames) } }
    public func mute(_ value: Bool) { update { $0.muted = value } }
    public func output(running: Bool, route: AudioRoute, sampleRate: Double, rendered: UInt64, audible: UInt64) {
        update {
            $0.running = $0.connected && running
            $0.route = route
            $0.sampleRate = (8_000...768_000).contains(sampleRate) ? UInt32(sampleRate.rounded()) : 0
            $0.rendered = min($0.decoded, rendered)
            $0.audible = min($0.rendered, audible)
        }
    }
    public var local: AudioStatistics? { state.snapshot.local }
    public func receive(_ value: AudioStatistics) { state.withLock { $0.peer = value } }
    public func snapshot(for role: SessionRole) -> AudioSnapshot? {
        let s = state.snapshot
        guard s.local != nil || s.peer != nil else { return nil }
        return AudioSnapshot(host: role == .host ? s.local : s.peer, viewer: role == .host ? s.peer : s.local)
    }
}
