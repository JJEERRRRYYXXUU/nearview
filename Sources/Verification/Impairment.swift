import Foundation
import SharedProtocol
import TransportCore

/// Delays and drops modeled *before* QUIC submission. The model never changes OS or interface settings.
public struct Impairment {
    public let lossPerMillion: Int, rttMS: Int, jitterMS: Int, bandwidthMbps: Int
    public let burst: Range<Int>?, outageMS: Range<Int>?
    public init(
        lossPerMillion: Int = 0, rttMS: Int = 0, jitterMS: Int = 0, bandwidthMbps: Int = 30,
        burst: Range<Int>? = nil, outageMS: Range<Int>? = nil
    ) throws {
        guard (0...1_000_000).contains(lossPerMillion), (0...500).contains(rttMS), (0...100).contains(jitterMS),
            (1...1000).contains(bandwidthMbps), (burst?.lowerBound ?? 1) >= 0,
            (outageMS?.lowerBound ?? 0) >= 0, (outageMS?.upperBound ?? 0) <= 86_400_000
        else { throw Fault.bounds }
        self.lossPerMillion = lossPerMillion
        self.rttMS = rttMS
        self.jitterMS = jitterMS
        self.bandwidthMbps = bandwidthMbps
        self.burst = burst
        self.outageMS = outageMS
    }
}
public struct FaultStats: Equatable, Codable {
    public var units = 0, segments = 0, lost = 0, dropped = 0, burst = 0, outage = 0, overflow = 0, retried = 0,
        peakUnits = 0, peakBytes = 0
    public init() {}
}
public struct FaultInjector {
    private struct InFlight {
        let packet: Packet, time: UInt64
        var size: Int { packet.body.count + Packet.header }
    }
    public enum Result: Equatable {
        case queued(UInt64)
        case loss, capacity, outage
    }
    public static let maxPackets = 3, maxBytes = 8 * 1024 * 1024, segmentSize = 1100
    private var scheduled = [InFlight]()
    private var seed: UInt64, available: UInt64 = 0
    public private(set) var stats = FaultStats(), retainedBytes = 0
    public var profile: Impairment
    public init(profile: Impairment, seed: UInt64) {
        self.profile = profile
        self.seed = seed
    }
    public var depth: Int { scheduled.count }
    public func ageMS(at time: UInt64) -> Double { available > time ? Double(available - time) / 1e6 : 0 }
    private mutating func random(_ n: Int) -> Int {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Int((seed >> 32) % UInt64(n))
    }
    private func offline(_ t: UInt64) -> Bool {
        guard let range = profile.outageMS else { return false }
        return range.contains(Int(t / 1_000_000))
    }
    public mutating func drain(at time: UInt64) -> [Packet] {
        var outgoing = [Packet]()
        while let next = scheduled.first, next.time <= time {
            scheduled.removeFirst()
            retainedBytes -= next.size
            if offline(next.time) || offline(time) {
                stats.outage += 1
                stats.dropped += 1
            } else {
                outgoing.append(next.packet)
            }
        }
        return outgoing
    }
    /// Times are nanoseconds relative to the test's own origin. Recovery IDRs and reliable
    /// messages pay a modeled retry interval. An outage can still cut the entire session.
    public mutating func enqueue(_ p: Packet, at now: UInt64, protect: Bool = false) -> Result {
        stats.units += 1
        let bytes = p.body.count + Packet.header
        guard now <= 86_400_000_000_000 else {
            stats.overflow += 1
            stats.dropped += 1
            return .capacity
        }
        if offline(now) {
            stats.outage += 1
            stats.dropped += 1
            return .outage
        }
        guard scheduled.count < Self.maxPackets, retainedBytes + bytes <= Self.maxBytes, ageMS(at: now) < 120 else {
            stats.overflow += 1
            stats.dropped += 1
            return .capacity
        }
        let segments = (bytes + Self.segmentSize - 1) / Self.segmentSize
        let burst = profile.burst?.contains(stats.units) ?? false
        var missing = 0
        for _ in 0..<segments {
            if random(1_000_000) < profile.lossPerMillion || burst { missing += 1 }
        }
        stats.segments += segments
        stats.lost += missing
        if burst { stats.burst += 1 }
        let rate = UInt64(profile.bandwidthMbps)
        let wireNS = (UInt64(bytes) * 8000 + rate - 1) / rate
        available = max(available, now) + wireNS
        var repair: UInt64 = 0
        if missing > 0 {
            guard protect || p.kind != .picture else {
                stats.dropped += 1
                return .loss
            }
            repair = UInt64(max(1, profile.rttMS)) * 1_000_000 + UInt64(missing * Self.segmentSize) * 8000 / rate
            stats.retried += 1
        }
        let jitter = random(2 * profile.jitterMS + 1) - profile.jitterMS
        let propagation = UInt64(max(0, profile.rttMS * 500 + jitter * 1000)) * 1000
        let due = max(scheduled.last?.time ?? 0, available + propagation + repair)
        scheduled.append(InFlight(packet: p, time: due))
        retainedBytes += bytes
        stats.peakUnits = max(stats.peakUnits, depth)
        stats.peakBytes = max(stats.peakBytes, retainedBytes)
        return .queued(due)
    }
    public mutating func resetQueue() {
        scheduled.removeAll()
        retainedBytes = 0
        available = 0
    }
}

/// Wall-clock adapter used by the authenticated transport integration test.
public final class ImpairedLink: @unchecked Sendable {
    private let link: QUICLink
    private let model: Locked<FaultInjector>
    private let origin = Mono.ns
    private let output = DispatchQueue(label: "nearview.test-delivery", qos: .userInitiated)
    private let stopped = Locked(false)
    public init(link: QUICLink, profile: Impairment, seed: UInt64) {
        self.link = link
        model = Locked(FaultInjector(profile: profile, seed: seed))
    }
    public var stats: FaultStats { model.withLock { $0.stats } }
    public func update(_ condition: Impairment) { model.withLock { $0.profile = condition } }
    public var queueAgeMS: Double { model.withLock { $0.ageMS(at: Mono.ns - origin) } }
    public var pending: Int { model.withLock { $0.depth } }
    @discardableResult public func send(_ packet: Packet, protect: Bool = false) -> FaultInjector.Result {
        guard !stopped.snapshot else { return .outage }
        let now = Mono.ns - origin
        let decision = model.withLock { $0.enqueue(packet, at: now, protect: protect) }
        if case .queued(let due) = decision {
            output.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: origin + due)) { [weak self] in
                guard let self, !self.stopped.snapshot else { return }
                let ready = self.model.withLock { $0.drain(at: Mono.ns - self.origin) }
                for next in ready where !self.stopped.snapshot { self.link.send(next) }
            }
        }
        return decision
    }
    public func cancel() {
        stopped.withLock { $0 = true }
        model.withLock { $0.resetQueue() }
    }
}
