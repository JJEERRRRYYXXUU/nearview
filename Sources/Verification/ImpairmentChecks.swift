import Foundation
import InputCore
import SharedProtocol
import TransportCore

public struct ScenarioResult: Codable, Equatable {
    public let name: String
    public var seconds: Int, source: Int, rawSuperseded: Int, usable: Int, skipped: Int, refresh: Int, repairs: Int,
        minimumMbps: Int, finalMbps: Int
    public var maxGapMS: Double, maxRepairMS: Double
    public var stats: FaultStats
}
public enum ImpairmentChecks {
    private static func profile(_ name: String, time: Int, period: Int) throws -> Impairment {
        switch name {
        case "loss-0.1": return try Impairment(lossPerMillion: 1_000, rttMS: 10, jitterMS: 2)
        case "loss-1": return try Impairment(lossPerMillion: 10_000, rttMS: 30, jitterMS: 5)
        case "loss-3", "loss-3-protected": return try Impairment(lossPerMillion: 30_000, rttMS: 60, jitterMS: 10)
        case "burst": return try Impairment(rttMS: 20, jitterMS: 3, burst: 120..<132)
        case "capacity":
            return try Impairment(
                rttMS: 20, jitterMS: 2, bandwidthMbps: time < period / 3 ? 30 : (time < 2 * period / 3 ? 10 : 5))
        case "thermal": return try Impairment(rttMS: 10, jitterMS: 2)
        case "outage-1": return try Impairment(rttMS: 10, jitterMS: 2, outageMS: 3000..<4000)
        case "outage-5": return try Impairment(rttMS: 30, jitterMS: 5, outageMS: 3000..<8000)
        case "outage-15": return try Impairment(rttMS: 60, jitterMS: 10, outageMS: 3000..<18000)
        default: throw Fault.unsupported
        }
    }
    /// Accelerated deterministic model. Packet sizes model 60 fps video at the chosen target.
    /// The last five seconds restore a clean path and verify a fresh tail, independent of wall time.
    private static func simulate(_ name: String, seconds: Int, seed: UInt64) throws -> ScenarioResult {
        let fps = 60
        let n = seconds * fps
        let period = (seconds - 5) * 1000
        let clean = try Impairment(rttMS: 10, jitterMS: 2, bandwidthMbps: 100)
        var injector = FaultInjector(profile: clean, seed: seed)
        var continuity = Continuity()
        var limiter = RefreshGate()
        let ceiling = name == "capacity" ? 30 : 15
        var controller = BitrateController(ceiling: ceiling)
        var low = ceiling
        var lastTime: UInt64 = 0
        var lastID: UInt64 = 0
        var lastRequest: UInt64?
        var lossTime: UInt64?
        var due: UInt64?
        var usable = 0
        var skips = 0
        var requests = 0
        var repairs = 0
        var maxGap = 0.0
        var maxRepair = 0.0
        var before = FaultStats()
        var encoded: UInt64 = 0
        var lastSequence: UInt64 = 0
        var rawSuperseded = 0
        let reliable = name == "loss-3-protected"
        func deliver(_ now: UInt64) throws {
            for packet in injector.drain(at: now) {
                guard packet.id > lastID else { throw CheckError("reordered transport") }
                var reader = Reader(packet.body)
                let sync = try reader.bit()
                let sequence = try reader.read(UInt64.self)
                let gap = sequence != lastSequence + 1
                lastSequence = sequence
                if gap && lossTime == nil { lossTime = lastTime }
                let decision = continuity.receive(sequence: sequence, sync: sync, now: now)
                lastID = packet.id
                if decision == .decode {
                    try require(!gap || sync, "missing reference was decoded")
                    if let started = lossTime {
                        try require(sync, "repaired without an IDR")
                        repairs += 1
                        maxRepair = max(maxRepair, Double(now - started) / 1e6)
                        lossTime = nil
                    }
                    maxGap = max(maxGap, Double(now - lastTime) / 1e6)
                    lastTime = now
                    usable += 1
                } else {
                    skips += 1
                    if decision == .requestIDR {
                        if let previous = lastRequest { try require(now - previous >= 250_000_000, "refresh storm") }
                        lastRequest = now
                        requests += 1
                        due = now + UInt64(injector.profile.rttMS) * 500_000
                    }
                }
            }
        }
        for slot in 0..<n {
            let now = UInt64(slot) * 1_000_000_000 / 60
            let t = Int(now / 1_000_000)
            let condition = t < period ? try profile(name, time: t, period: period) : clean
            injector.profile = condition
            try deliver(now)
            if let deadline = due, now >= deadline {
                limiter.request()
                due = nil
            }
            if slot % 15 == 0 {
                let current = injector.stats
                let loss = Double(current.lost - before.lost) / Double(max(1, current.segments - before.segments))
                let congested = current.overflow > before.overflow
                let age = injector.ageMS(at: now)
                let thermal = (name == "thermal" && t >= 3000 && t < period / 2) ? 2 : 0
                let signals = Feedback(
                    rttMS: Double(condition.rttMS) + age, ageMS: congested ? max(40, age) : age, loss: loss,
                    thermal: thermal)
                let rate = controller.observe(signals, at: now)
                low = min(low, rate)
                before = current
            }
            if injector.depth >= FaultInjector.maxPackets || injector.ageMS(at: now) >= 110 {
                rawSuperseded += 1
                continue
            }
            encoded += 1
            let sync = limiter.consume(at: now) || encoded % 120 == 1
            let target = controller.rate * 1_000_000 / (8 * fps)
            let size = sync ? min(150_000, 2 * target) : max(128, target * (80 + slot % 41) / 100)
            var head = Bytes()
            head.bit(sync)
            head.put(encoded)
            var body = head.data
            body.append(Data(count: size - head.data.count))
            let packet = try Packet(.picture, session: 1, id: UInt64(slot + 1), body: body)
            _ = injector.enqueue(packet, at: now, protect: sync || reliable)
            try require(injector.depth <= 3 && injector.retainedBytes <= FaultInjector.maxBytes, "queue overflow")
        }
        try deliver(UInt64(seconds) * 1_000_000_000)
        let stats = injector.stats
        try require(
            lastID == n && !continuity.waiting && lossTime == nil && injector.depth == 0 && injector.retainedBytes == 0,
            "stale tail \(name)")
        try require(
            rawSuperseded + usable + skips + stats.dropped == n && requests <= seconds * 4 + 1,
            "delivery accounting \(name)")
        if reliable {
            try require(
                stats.retried > 0 && stats.dropped == 0 && skips == 0 && repairs == 0 && maxGap < 500,
                "protected frame recovery")
        } else if name.hasPrefix("loss") {
            try require(stats.lost > 0 && repairs > 0 && maxRepair < 1500, "bounded loss repair \(name) \(maxRepair)")
        }
        if name.hasPrefix("outage") {
            try require(stats.outage > 0 && repairs > 0 && maxGap < 16_000, "outage recovery \(name)")
        }
        if name == "burst" { try require(stats.burst > 0 && repairs > 0, "burst recovery") }
        if name == "capacity" { try require(low <= 4, "failed to adapt below 5 Mb/s cap") }
        if name == "thermal" { try require(low < 30 && controller.rate > low, "thermal recovery") }
        return ScenarioResult(
            name: name, seconds: seconds, source: n, rawSuperseded: rawSuperseded, usable: usable, skipped: skips,
            refresh: requests, repairs: repairs,
            minimumMbps: low, finalMbps: controller.rate, maxGapMS: maxGap, maxRepairMS: maxRepair, stats: stats)
    }
    private static func outages() throws {
        for seconds in 1...15 {
            let mock = MockInputInjector()
            let trace = try Trace()
            let auth = try InputAuthority(session: 9, geometry: 3, injector: mock, trace: trace)
            let start: UInt64 = 1_000_000_000
            var now = start
            let client = RemoteController(session: 9, trace: trace) { p in auth.receive(p, now: now, permitted: true) }
            client.setGeometry(3)
            try client.receive(auth.enableLocally(now: start, permitted: true))
            guard let prompt = auth.tick(now: start, localConsent: true, permitted: true) else { throw Fault.missing }
            try client.receive(prompt)
            try require(client.submit(.key(225, true)) && client.submit(.button(.primary, true)), "hold before loss")
            var faults = FaultInjector(profile: try Impairment(outageMS: 1000..<(1000 + 1000 * seconds)), seed: 97)
            for step in 1...(seconds * 20) {
                now = start + UInt64(step) * 50_000_000
                if let heartbeat = auth.tick(now: now, localConsent: true, permitted: true) {
                    try require(faults.enqueue(heartbeat, at: now) == .outage, "heartbeat escaped outage")
                }
                if step >= 20 {
                    try require(auth.held == 0 && auth.permission == .viewOnly, "stuck input after lease expiry")
                }
            }
            try mustReject("replayed heartbeat after outage") { try client.receive(prompt) }
            try require(
                !client.submit(.key(5, true)) && mock.events.count == 4 && auth.held == 0, "outage did not cut grant")
        }
    }
    private static func controller() throws {
        var c = BitrateController(ceiling: 30)
        let clear = Feedback(rttMS: 5, ageMS: 0, loss: 0, thermal: 0)
        _ = c.observe(clear, at: 1)
        let hot = c.observe(Feedback(rttMS: 55, ageMS: 90, loss: 0.0, thermal: 2), at: 250_000_001)
        try require(hot <= 15, "rapid backoff")
        for i in 2...21 { _ = c.observe(clear, at: UInt64(i) * 250_000_000 + 1) }
        try require(c.rate == hot, "early ramp")
        _ = c.observe(clear, at: 5_500_000_001)
        try require(c.rate > hot && c.rate <= 20, "conservative ramp")
        var mild = BitrateController(ceiling: 15)
        for i in 0..<240 {
            _ = mild.observe(
                Feedback(rttMS: 12, ageMS: 1, loss: i % 15 == 0 ? 0.01 : 0, thermal: 0), at: UInt64(i) * 250_000_000)
        }
        try require(mild.rate == 15, "isolated losses must not ratchet down indefinitely")
        var gate = RefreshGate()
        var forced = 0
        for i in 0..<10000 {
            gate.request()
            if gate.consume(at: UInt64(i) * 1_000_000) { forced += 1 }
        }
        try require(forced == 40, "sender refresh gate")
        let full = try Packet(.picture, session: 1, id: 1, body: Data(count: AccessUnit.maxSize))
        var box = FaultInjector(profile: try Impairment(bandwidthMbps: 5), seed: 33)
        _ = box.enqueue(full, at: 0)
        try require(
            box.enqueue(full, at: 1) == .capacity && box.retainedBytes <= FaultInjector.maxBytes, "byte capacity")
        box.resetQueue()
        try require(box.retainedBytes == 0 && box.depth == 0, "cancel queue")
    }
    public static func run(seconds: Int = 60, save: Bool = false) throws {
        guard (30...3600).contains(seconds) else { throw Fault.bounds }
        try controller()
        try outages()
        let seed: UInt64 = 0x4e56
        var results = [ScenarioResult]()
        for scenario in [
            "loss-0.1", "loss-1", "loss-3", "loss-3-protected", "burst", "capacity", "thermal", "outage-1", "outage-5",
            "outage-15",
        ] {
            let row = try simulate(scenario, seconds: seconds, seed: seed)
            let replay = try simulate(scenario, seconds: seconds, seed: seed)
            try require(replay == row, "non-deterministic replay")
            results.append(row)
            if save {
                print(
                    "\(scenario) usable \(row.usable)/\(row.source), repairs \(row.repairs), worst gap \(Int(row.maxGapMS)) ms, peak \(row.stats.peakUnits)"
                )
            }
        }
        if save {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(results).write(to: URL(fileURLWithPath: ".build/impairment.json"), options: .atomic)
        }
        print(
            "10 deterministic scenarios × \(seconds) s × two passes, 15 outage cutoffs, 10,000 refresh requests bounded"
        )
    }
}
