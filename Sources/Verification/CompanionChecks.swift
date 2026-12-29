#if os(macOS)
import ClientCore
import Foundation
import HostCore
import MediaCore
import SharedProtocol
import TransportCore

/// One clock, ephemeral mTLS peers, synthetic pixels and tones, memory-only
/// text delivery and a simulated output device. Nothing goes to a speaker,
/// the general pasteboard, Keychain, or the OS input subsystem.
public enum CompanionChecks {
    private struct Timing: Encodable {
        let n: Int, p50: Double, p95: Double
        init(_ ms: [Double]) throws {
            guard !ms.isEmpty else { throw Fault.missing }
            let sorted = ms.sorted()
            n = ms.count
            p50 = sorted[Int(ceil(Double(ms.count) * 0.50)) - 1]
            p95 = sorted[Int(ceil(Double(ms.count) * 0.95)) - 1]
        }
    }
    private struct Results: Encodable {
        let codec: String
        let videoMS: Timing
        let opusDecodeMS: Timing?, simulatedRenderMS: Timing?
        let audioDrops: UInt32
        let activeKbps, idleKbps: UInt32
        let idleCallbacks, idleFrames: Int
        let refinementCount: UInt32
        let dirtyToActiveMS, dirtyToDecodeMS: Double
        let finalMotionEdgeMAE, refinedEdgeMAE: Double
    }
    private static func wait(_ name: String, until test: () -> Bool) throws {
        let deadline = Mono.ns + 6_000_000_000
        while !test() {
            guard Mono.ns < deadline else { throw CheckError("Timed out waiting for \(name)") }
            Thread.sleep(forTimeInterval: 0.005)
        }
    }
    private static func checkText(host: Publisher, viewer: Receiver) throws {
        let text = "synthetic clipboard canary Δ"
        let delivery = Locked(false)
        viewer.clipboard.observe(
            change: { _ in }, delivery: { value, _ in delivery.withLock { $0 = value == text } })
        try require(!host.clipboard.consent.enabled && !viewer.clipboard.consent.enabled, "clipboard default")
        host.clipboard.setEnabled(true)
        try require(!host.clipboard.send(text, types: []), "one-sided consent")
        viewer.clipboard.setEnabled(true)
        try wait("dual consent") { host.clipboard.consent.active && viewer.clipboard.consent.active }
        try require(host.clipboard.send(text, types: []), "synthetic transfer")
        try wait("text delivery") { delivery.snapshot }
        try require(!viewer.clipboard.send(text, types: []), "clipboard echo")
        viewer.clipboard.setEnabled(false)
        try wait("revocation") { !host.clipboard.consent.active }
        host.clipboard.setEnabled(false)
    }

    public static func run(frames: Int = 60, audio: Bool = true, hevc: Bool = false, save: Bool = false) throws {
        guard (40...1800).contains(frames) else { throw Fault.bounds }
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(preset: hevc ? .hevcRealtime : .h264Realtime)
        func trace(_ role: String) throws -> Trace {
            let url = URL(fileURLWithPath: ".build/companion-\(role).jsonl")
            return try Trace(file: save ? url : nil, retain: 120_000, metrics: SessionMetrics())
        }
        let tx = try trace("host")
        let rx = try trace("viewer")
        let video = try SyntheticFrameSource(spec, trace: tx)
        let host = try Publisher(
            source: ToneSource(video: video), spec: spec, lan: .loopbackOnly, port: 0,
            identity: a, peer: b.pin, trace: tx, audioEnabled: audio, profile: .textPriority)
        let bound = Locked<UInt16?>(nil)
        host.onListening = { port in bound.withLock { $0 = port } }
        host.start()
        defer { host.stop() }
        try wait("listener") { bound.snapshot != nil }
        guard let port = bound.snapshot else { throw Fault.missing }
        let viewer = try Receiver(
            host: LAN.loopbackOnly.address, port: port, identity: b, peer: a.pin, trace: rx,
            deviceAudio: false)
        let last = Locked((motion: Optional<RawFrame>.none, newest: Optional<RawFrame>.none))
        viewer.onFrame = { frame in
            last.withLock {
                $0.motion = $0.newest
                $0.newest = frame
            }
        }
        let rendered = Locked([Double]())
        let sink = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "nearview.verification.sink"))
        if audio, let buffer = viewer.audio?.buffer {
            sink.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .microseconds(250))
            sink.setEventHandler {
                var left = [Float](repeating: 0, count: OpusPacket.frames)
                var right = left
                let timestamp = left.withUnsafeMutableBufferPointer { l in
                    right.withUnsafeMutableBufferPointer { r in buffer.render(left: l, right: r) }
                }
                if let timestamp, left.contains(where: { abs($0) > 0.02 }) {
                    let ms = Double(Mono.ns - timestamp) / 1e6
                    rendered.withLock { $0.append(ms) }
                }
            }
        }
        sink.resume()
        defer { sink.cancel() }
        viewer.start()
        defer { viewer.stop() }
        try wait("warmup") { rx.total(.decoded) >= 10 }
        try require(host.negotiated.contains(.audioOpusV1) == audio, "audio toggle")
        try require(!host.acceptsInput && host.negotiated == viewer.negotiated, "view-only negotiation")
        try checkText(host: host, viewer: viewer)
        let deadline = Mono.ns + UInt64(frames) * 40_000_000 + 4_000_000_000
        while rx.total(.decoded) < frames {
            guard Mono.ns < deadline, viewer.active else { throw Fault.timeout }
            Thread.sleep(forTimeInterval: 0.002)
        }
        video.freeze(true)
        try wait("one refinement and idle") { tx.features.local().idle && tx.total(.refined) == 1 }
        let idleStart = tx.total(.idle)
        let encoded = tx.total(.f4)
        let probeCount = rx.total(.probe)
        let pair = last.snapshot
        guard let motion = pair.motion, let sharp = pair.newest else { throw Fault.missing }
        let markers = try Fidelity.readIDs(sharp.pixel)
        try require(markers.frame == motion.id && sharp.id == motion.id + 1, "refined wrong capture")
        let reference = try video.frame(id: motion.id)
        let before = try Fidelity(source: reference.pixel, decoded: motion.pixel)
        let after = try Fidelity(source: reference.pixel, decoded: sharp.pixel)
        try wait("idle callbacks and peer counters") {
            tx.total(.idle) >= idleStart + 65 && rx.total(.probe) > probeCount
                && rx.features.snapshot(for: .viewer).idle
        }
        let still = tx.features.local()
        guard let activeRate = still.activeKbps, let idleRate = still.idleKbps else { throw Fault.missing }
        let idleFrames = tx.total(.f4) - encoded
        let callbacks = tx.total(.idle) - idleStart
        try require(
            still.idle && still.refinements == 1 && still.idleEntries == 1 && idleFrames == 0,
            "redundant static video")
        try require(Double(idleRate) < Double(activeRate) * 0.05, "idle rate above threshold")
        try require(rx.features.snapshot(for: .viewer).refinements == 1, "peer static counters")
        video.freeze(false)
        try wait("next changed frame") { rx.total(.decoded) >= encoded + 3 }
        try require(!tx.features.local().idle && tx.total(.videoActive) == 2, "missed wake")
        try require(host.hardware == true && viewer.hardware == true, "hardware readback")
        viewer.stop()
        host.stop()
        host.waitForEncoder()
        sink.cancel()
        try tx.flush()
        try rx.flush()
        let source = tx.samples
        let client = rx.samples
        func matched(_ start: Stage, _ end: Stage) -> [UInt64: Double] {
            var times = [UInt64: UInt64]()
            var ms = [UInt64: Double]()
            for sample in source where sample.stage == start {
                if let id = sample.frame { times[id] = sample.ns + tx.origin }
            }
            for sample in client where sample.stage == end {
                if let id = sample.frame, let t = times[id], t <= sample.ns + rx.origin {
                    ms[id] = Double(sample.ns + rx.origin - t) / 1e6
                }
            }
            return ms
        }
        let videoTimes = matched(.f1, .f9)
        let audioTimes = matched(.audioCapture, .audioDecode)
        let motionTimes = videoTimes.filter { $0.key > 10 && $0.key <= motion.id }
        guard let dirty = source.first(where: { $0.stage == .f2 && $0.frame == sharp.id + 1 }),
            let active = source.last(where: { $0.stage == .videoActive }), active.ns >= dirty.ns,
            let wake = videoTimes[sharp.id + 1]
        else { throw CheckError("missing first dirty frame") }
        let wakeMS = Double(active.ns - dirty.ns) / 1e6
        try require(wakeMS < 1000 / Double(spec.fps), "wake delayed by a frame")
        try require(motionTimes.count >= frames - 12, "unmatched video")
        if audio {
            try require(rendered.snapshot.count >= 100 && audioTimes.count >= 100, "too few markers")
        } else {
            try require(audioTimes.isEmpty && tx.total(.audioCapture) == 0, "audio while disabled")
        }
        let results = try Results(
            codec: spec.preset.rawValue, videoMS: Timing(Array(motionTimes.values)),
            opusDecodeMS: audio ? Timing(Array(audioTimes.values)) : nil,
            simulatedRenderMS: audio ? Timing(rendered.snapshot) : nil,
            audioDrops: tx.features.local().audioDrops + rx.features.local().audioDrops,
            activeKbps: activeRate, idleKbps: idleRate, idleCallbacks: callbacks, idleFrames: idleFrames,
            refinementCount: still.refinements, dirtyToActiveMS: wakeMS, dirtyToDecodeMS: wake,
            finalMotionEdgeMAE: before.edgeMAE, refinedEdgeMAE: after.edgeMAE)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        print(String(decoding: try encoder.encode(results), as: UTF8.self))
    }
}
#endif
