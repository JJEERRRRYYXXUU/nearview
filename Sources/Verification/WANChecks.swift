import Foundation
import SharedProtocol
import TransportCore

/// A deterministic, millisecond-clock queue model. It does not shape a real
/// interface, synthesize QUIC loss recovery or claim cellular measurements.
public enum WANChecks {
    public enum Profile: String, CaseIterable, Sendable {
        case direct, congested, step, cellular
        var rtt: Int { self == .congested ? 95 : (self == .cellular ? 45 : 40) }
        var jitter: Int { self == .congested || self == .cellular ? 25 : (self == .direct ? 10 : 4) }
        func capacity(ms: Int) -> Int {
            switch self {
            case .direct: return 7000
            case .cellular: return 24_000
            case .congested: return 2750
            case .step: return (8000..<16000).contains(ms) ? 2500 : 8000
            }
        }
    }
    public struct Result: Encodable, Equatable {
        public let profile: String
        public let captures, sent, freshnessDrops, waiting, maxInFlight, startKbps: Int
        public let queueP50US, queueP95US, queuePeakUS: Int
        public let bottleneckP95US, bottleneckPeakUS: Int
        public let firstCutMS: Int?
        public let targetKbps, deliveredKbps: [Int]
    }
    private struct Ack {
        let due: Int, lastWrite: Int, bytes: Int
        var sample: Double { Double(due - lastWrite) }
    }
    private struct Chunk {
        let due, bytes: Int
        let final: Bool, frame: Int
    }
    private struct Random {
        var seed: UInt64 = 731
        mutating func offset(_ span: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 32) % UInt64(2 * span + 1)) - span
        }
    }

    public static func replay(_ profile: Profile, seed: UInt64 = 731) -> Result {
        var abr = PathController(ceilingMbps: profile == .cellular ? 20 : 15, overlay: true)
        let start = abr.targetKbps
        var pacer = VideoPacer()
        var pending = [Ack]()
        var probes = [Ack]()
        var writes = [Chunk]()
        var network = 0.0
        var peak = 0
        var sent = 0
        var captures = 0
        var replaced = 0
        var estimated = [Int]()
        var physical = [Int]()
        var targets = [Int]()
        var delivered = [Int]()
        var firstCut: Int?
        var rng = Random(seed: seed)
        var available = false
        var wake = false
        var videoBytes = 0
        let seconds = 30
        for ms in 0..<(seconds * 1000) {
            let now = UInt64(ms) * 1_000_000
            // Leave 96 kb/s for Opus. Charge 6% for transport framing.
            let service = Double(profile.capacity(ms: ms) - 96) / 8
            let drained = min(network, service)
            network -= drained
            videoBytes += Int(drained / 1.06)
            let before = abr.targetKbps
            while let event = pending.first, event.due <= ms {
                pending.removeFirst()
                wake = true
                abr.sample(event.sample, at: now)
            }
            while let event = probes.first, event.due <= ms {
                probes.removeFirst()
                abr.sample(event.sample, at: now)
            }
            if ms % 250 == 0 {
                let delay = profile.rtt + rng.offset(profile.jitter) + Int(ceil(network / service))
                probes.append(Ack(due: ms + delay, lastWrite: ms, bytes: 0))
            }
            let held = pending.count + (writes.isEmpty ? 0 : 1)
            // 60 Hz producer, only the newest raw candidate survives a missed permit.
            if ms * 60 >= captures * 1000 {
                captures += 1
                if available { replaced += 1 }
                available = true
                wake = true
            }
            if available && wake {
                wake = false
                let base = pending.first?.lastWrite ?? ms
                let age = abr.backlog(waitingMS: Double(ms - base), overdueMS: 0, fallbackRTT: 0)
                abr.pressure(Feedback(rttMS: abr.rtt.latest, ageMS: age, loss: 0, thermal: 0), at: now)
                let complexity = 100 + rng.offset(15)
                let outstanding = pending.reduce(0) { $0 + $1.bytes }
                if let budget = abr.budget, writes.isEmpty, held < abr.flightLimit, age < 35,
                    abr.canSend(inFlightBytes: outstanding), pacer.available(budget, at: now)
                {
                    let bytes = budget.kbps * 1000 * complexity / (60 * 8 * 100)
                    if budget.admits(bytes: bytes, outstanding: outstanding),
                        pacer.charge(bytes, budget: budget, at: now)
                    {
                        available = false
                        sent += 1
                        peak = max(peak, held + 1)
                        for offset in stride(from: 0, to: bytes, by: budget.quantum) {
                            let time = ms + Int((budget.durationNS(bytes: offset) + 999_999) / 1_000_000)
                            writes.append(
                                Chunk(
                                    due: time, bytes: min(bytes - offset, budget.quantum),
                                    final: offset + budget.quantum >= bytes, frame: bytes))
                        }
                    }
                }
            }
            while let part = writes.first, part.due <= ms {
                writes.removeFirst()
                network += Double(part.bytes) * 1.06
                if part.final {
                    wake = true
                    let path = profile.rtt + rng.offset(profile.jitter)
                    let arrival = ms + path + Int(ceil(network / service))
                    // Preserve byte-stream order. Periodic coalescing mimics a relay stall.
                    let burst = profile == .congested && ms % 500 < 100 ? 25 : 1
                    let due = max(pending.last?.due ?? ms, (arrival + burst - 1) / burst * burst)
                    pending.append(Ack(due: due, lastWrite: ms, bytes: part.frame))
                }
            }
            if profile == .step && ms >= 8000 && ms < 16000 && firstCut == nil && abr.targetKbps < before {
                firstCut = ms - 8000
            }
            estimated.append(Int((abr.rtt.queueDelay * 1000).rounded()))
            physical.append(Int((network * 1000 / service).rounded()))
            if ms % 1000 == 999 {
                targets.append(abr.targetKbps)
                delivered.append(videoBytes * 8 / 1000)
                videoBytes = 0
            }
        }
        estimated.sort()
        physical.sort()
        return Result(
            profile: profile.rawValue, captures: captures, sent: sent, freshnessDrops: replaced,
            waiting: available ? 1 : 0,
            maxInFlight: peak, startKbps: start,
            queueP50US: estimated[estimated.count / 2], queueP95US: estimated[estimated.count * 95 / 100],
            queuePeakUS: estimated.last ?? 0, bottleneckP95US: physical[physical.count * 95 / 100],
            bottleneckPeakUS: physical.last ?? 0, firstCutMS: firstCut, targetKbps: targets, deliveredKbps: delivered)
    }
    public static func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        // Preserve the three-path benchmark schema for archived comparisons.
        try encoder.encode([Profile.direct, .congested, .step].map { replay($0) }).write(to: URL(fileURLWithPath: ".build/wan.json"))
    }
}
