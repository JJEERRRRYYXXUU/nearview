import Foundation
import MediaCore
import SharedProtocol
import TransportCore

/// Real QUIC, real encoder and decoder. Only generated media passes through a seeded pre-send model.
public enum ImpairedLoop {
    private struct Measurement {
        var sent = 0, decoded = 0, skipped = 0, requests = 0, recoveries = 0
        var latest: UInt64 = 0, requestedAt: UInt64 = 0, largestDelta: UInt64 = 0
        var minRate = 15, peakWaitMS = 0.0
        var failed = false
    }
    public struct Totals: Codable {
        public var protected: Bool, rawSuperseded: Int, frames: Int, decoded: Int, skipped: Int, requests: Int,
            recoveries: Int, minRate: Int
        public var worstRepairFrames: UInt64, lastID: UInt64
        public var stats: FaultStats
    }
    public static func run(frames: Int = 300, save: Bool = false, protected: Bool = false) throws {
        guard (240...36000).contains(frames) else { throw Fault.bounds }
        let trace = try Trace()
        let pair = try LoopPair(trace: trace)
        defer { pair.stop() }
        guard let server = pair.server.snapshot else { throw Fault.state }
        let spec = try VideoSpec()
        let source = try SyntheticFrameSource(spec)
        let encoder = try VideoEncoder(spec)
        let clean = try Impairment(rttMS: 10, jitterMS: 2, bandwidthMbps: 100)
        let light = try Impairment(lossPerMillion: 1_000, rttMS: 10, jitterMS: 2, bandwidthMbps: 30, burst: 30..<36)
        let medium = try Impairment(
            lossPerMillion: 10_000, rttMS: 30, jitterMS: 5, bandwidthMbps: 10, outageMS: 1500..<2500)
        let heavy = try Impairment(lossPerMillion: 30_000, rttMS: 60, jitterMS: 10, bandwidthMbps: 5)
        let channel = ImpairedLink(link: server, profile: light, seed: 0x4e56)
        defer { channel.cancel() }
        let result = Locked(Measurement())
        let refresh = Locked(RefreshGate())
        let final = DispatchSemaphore(value: 0)
        var decoder: VideoDecoder?
        var continuity = Continuity()
        var previous: UInt64 = 0
        pair.clientPacket = { [weak pair] packet in
            guard let pair else { throw Fault.closed }
            if packet.kind == .config {
                decoder = try VideoDecoder(VideoConfig(wire: packet.body))
                return
            }
            guard let decoder else { throw Fault.missing }
            let (sequence, unit) = try AccessUnit.unpack(packet, hevc: false)
            let gap = sequence != previous + 1
            previous = sequence
            if gap { decoder.invalidateReferences() }
            let decision = continuity.receive(sequence: sequence, sync: unit.sync, now: Mono.ns)
            if decision != .decode {
                result.withLock { $0.skipped += 1 }
                if decision == .requestIDR {
                    result.withLock { s in
                        s.requests += 1
                        if s.requestedAt == 0 { s.requestedAt = unit.id }
                    }
                    pair.client.send(try Packet(.refresh, session: pair.session, id: unit.id))
                }
                return
            }
            let image = try decoder.decode(unit)
            let ids = try Fidelity.readIDs(image.pixel)
            result.withLock { s in
                if ids.frame != unit.id || unit.id <= s.latest || (gap && !unit.sync) { s.failed = true }
                if s.requestedAt > 0 {
                    if !unit.sync { s.failed = true }
                    s.largestDelta = max(s.largestDelta, unit.id - s.requestedAt)
                    s.requestedAt = 0
                    s.recoveries += 1
                }
                s.decoded += 1
                s.latest = unit.id
            }
            if unit.id == frames { final.signal() }
        }
        pair.serverPacket = { packet in
            guard packet.kind == .refresh else { throw Fault.malformed }
            refresh.withLock { $0.request() }
        }
        var rate = BitrateController(ceiling: 15)
        var previousStats = FaultStats()
        var lastRate = 15
        var encoded: UInt64 = 0
        var superseded = 0
        let start = Mono.ns
        for i in 1...frames {
            try autoreleasepool {
                let target = start + UInt64(i - 1) * 1_000_000_000 / 60
                let now = Mono.ns
                if target > now { Thread.sleep(forTimeInterval: Double(target - now) / 1e9) }
                let condition = i <= 60 ? light : (i <= 165 ? medium : (i <= frames - 60 ? heavy : clean))
                channel.update(condition)
                let stamp = Mono.ns
                if i % 16 == 1 {
                    let stats = channel.stats
                    let loss =
                        Double(stats.lost - previousStats.lost)
                        / Double(max(1, stats.segments - previousStats.segments))
                    let feedback = Feedback(
                        rttMS: Double(condition.rttMS), ageMS: channel.queueAgeMS, loss: loss, thermal: 0)
                    let target = rate.observe(feedback, at: stamp)
                    if lastRate != target {
                        try encoder.setBitrate(target)
                        lastRate = target
                    }
                    result.withLock { $0.minRate = min($0.minRate, target) }
                    previousStats = stats
                }
                if channel.pending >= FaultInjector.maxPackets || channel.queueAgeMS >= 110 {
                    superseded += 1
                    return
                }
                encoded += 1
                let force = refresh.withLock { $0.consume(at: stamp) } || i == 1
                let unit = try encoder.encode(source.frame(id: UInt64(i)), forceIDR: force)
                if i == 1, let config = encoder.config {
                    server.send(try Packet(.config, session: pair.session, id: 1, body: config.wire))
                }
                let packet = try Packet(
                    .picture, session: pair.session, id: unit.id, body: unit.payload(sequence: encoded))
                _ = channel.send(packet, protect: unit.sync || protected)
                try require(channel.pending <= FaultInjector.maxPackets, "wall clock queue")
            }
        }
        try require(final.wait(timeout: .now() + 3) == .success, "failed to recover final ID")
        let m = result.snapshot
        let stats = channel.stats
        try require(
            m.latest == frames && !m.failed && m.requestedAt == 0 && m.requests > 0 && m.recoveries > 0
                && m.minRate < 15, "fresh protected picture")
        try require(
            stats.lost > 0 && stats.burst > 0 && stats.outage > 0 && stats.peakUnits <= 3
                && stats.peakBytes <= FaultInjector.maxBytes, "fault profile inactive")
        try require(superseded + m.decoded + m.skipped + stats.dropped == frames, "impaired delivery accounting")
        let resultRow = Totals(
            protected: protected, rawSuperseded: superseded, frames: frames, decoded: m.decoded, skipped: m.skipped,
            requests: m.requests, recoveries: m.recoveries, minRate: m.minRate, worstRepairFrames: m.largestDelta,
            lastID: m.latest, stats: stats)
        if save {
            let coder = JSONEncoder()
            coder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try coder.encode(resultRow).write(
                to: URL(fileURLWithPath: protected ? ".build/protected-loop.json" : ".build/impaired-loop.json"),
                options: .atomic)
        }
        channel.cancel()
        try pair.teardown()
        print(
            "Impaired QUIC latest ID \(m.latest) / \(frames), decoded \(m.decoded), superseded \(superseded), skipped \(m.skipped), expired \(stats.dropped), repairs \(m.recoveries), peak \(stats.peakUnits)"
        )
    }
}
