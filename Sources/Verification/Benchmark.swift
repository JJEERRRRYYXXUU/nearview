#if os(macOS)
import Foundation
import CoreImage
import CoreVideo
import Metal
import SharedProtocol
import MediaCore
import TransportCore
import ClientCore

private final class BGRASource {
    private let context = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
    private let image: CVPixelBuffer, color: CGColorSpace
    init(_ spec: VideoSpec) throws {
        var pixels: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        guard
            CVPixelBufferCreate(nil, spec.width, spec.height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pixels)
                == 0,
            let pixels, let bt709 = CGColorSpace(name: CGColorSpace.itur_709)
        else { throw Fault.hardware }
        image = pixels
        color = bt709
        spec.tag(image)
    }
    func convert(_ frame: RawFrame) -> RawFrame {
        let source = CIImage(cvPixelBuffer: frame.pixel, options: [.colorSpace: color])
        context.render(source, to: image, bounds: source.extent, colorSpace: color)
        return RawFrame(id: frame.id, pixel: image, displayNS: frame.displayNS)
    }
}
private struct Metrics: Codable {
    let median: Double, p95: Double, p99: Double, maximum: Double, n: Int
    init(_ data: [Double]) {
        let sorted = data.sorted()
        func quantile(_ percentile: Double) -> Double {
            sorted.isEmpty ? 0 : sorted[Int(ceil(Double(sorted.count) * percentile)) - 1]
        }
        median = quantile(0.5)
        p95 = quantile(0.95)
        p99 = quantile(0.99)
        maximum = sorted.last ?? 0
        n = sorted.count
    }
}
private struct TrialResult: Codable {
    var profile: String, renderer: String, path: String, hardwareEncode: String, hardwareDecode: String
    var target: Int, frames: Int, warmup: Int, decoded: Int, submitted: Int, expired: Int, skipped: Int, requests: Int,
        recovered: Int
    var durationMS: Double, actualMbps: Double, uniqueFPS: Double, decodeFPS: Double
    var psnr: Double, ssim: Double, edge: Double, samples: Int, maxPatch: Int
    var timings: [String: Metrics], rttMS: Double
}
private final class RenderProbe {
    let metal: MetalRenderer?, texture: MTLTexture?, sample: SampleRenderer?
    init(_ kind: RenderPath, spec: VideoSpec) throws {
        if kind == .metal {
            let gpu = try MetalRenderer()
            metal = gpu
            texture = try gpu.target(width: spec.width, height: spec.height)
            sample = nil
        } else {
            metal = nil
            texture = nil
            sample = SampleRenderer()
        }
    }
    func submit(_ frame: RawFrame, trace: Trace) throws -> Bool {
        if let metal, let texture { return try metal.draw(frame, to: texture, trace: trace, wait: true) }
        if let sample { return try sample.enqueue(frame, trace: trace) }
        return false
    }
    deinit { sample?.clear() }
}

private final class Trial {
    let label: String, spec: VideoSpec, path: DeliveryMode, renderer: RenderPath, warmup: Int, frames: Int
    let source: SyntheticFrameSource, encoder: VideoEncoder, bgra: BGRASource?
    let display: RenderProbe, trace: Trace
    let link: LoopPair
    let done = DispatchSemaphore(value: 0)
    struct Reply {
        var pixel: RawFrame?
        var ack: UInt64 = 0
        var refresh = false
        var sent = false
    }
    let reply = Locked(Reply())
    var decoder: VideoDecoder?
    var continuity = Continuity()
    var lastConfig: VideoConfig?
    init(index: Int, mbps: Int, path: DeliveryMode, renderer: RenderPath, warmup: Int, frames: Int) throws {
        label = "E\(index+1)"
        self.path = path
        self.renderer = renderer
        self.warmup = warmup
        self.frames = frames
        let preset: MediaPreset = index == 4 ? .h264Realtime : MediaPreset.allCases[index]
        spec = try VideoSpec(mbps: mbps, preset: preset)
        source = try SyntheticFrameSource(spec)
        encoder = try VideoEncoder(spec)
        bgra = index == 4 ? try BGRASource(spec) : nil
        display = try RenderProbe(renderer, spec: spec)
        trace = try Trace(retain: (warmup + frames) * 16 + 1024)
        link = try LoopPair(trace: trace)
        link.clientPacket = { [weak self] packet in
            try autoreleasepool { try self?.receive(packet) }
        }
        link.serverPacket = { [weak self] packet in
            guard let self else { throw Fault.closed }
            if packet.kind == .refresh {
                reply.withLock { $0.refresh = true }
                return
            }
            guard packet.kind == .ack else { throw Fault.state }
            reply.withLock { $0.ack = packet.id }
            done.signal()
        }
    }
    func receive(_ packet: Packet) throws {
        if packet.kind == .config {
            decoder = try VideoDecoder(VideoConfig(wire: packet.body))
            continuity.invalidate()
            return
        }
        guard let decoder else { throw Fault.state }
        let id = packet.id
        trace.mark(.f7, id)
        let (seq, unit) = try AccessUnit.unpack(packet, hevc: spec.preset.hevc)
        switch continuity.receive(sequence: seq, sync: unit.sync, now: Mono.ns) {
        case .requestIDR:
            decoder.invalidateReferences()
            link.client.send(try Packet(.refresh, session: link.session, id: id))
        case .skip: break
        case .decode:
            trace.mark(.f8, id)
            let output = try decoder.decode(unit)
            trace.mark(.f9, id)
            let sent = try display.submit(output, trace: trace)
            reply.withLock {
                $0.pixel = output
                $0.sent = sent
            }
        }
        link.client.send(try Packet(.ack, session: link.session, id: id, body: Data([0])))
    }
    func run() throws -> TrialResult {
        guard let server = link.server.snapshot else { throw Fault.closed }
        var bytes = 0
        var decoded = 0
        var submitted = 0
        var expired = 0
        var skipped = 0
        var requests = 0
        var recovered = 0
        var maxPatch = 0
        var samples = [Fidelity]()
        var force = false
        var anchor = Mono.ns
        var measurement = UInt64(0)
        var last = UInt64(0)
        var lostAt: UInt64?
        var repairs = [Double]()
        for i in 1...(warmup + frames) {
            try autoreleasepool {
                let measured = i > warmup
                let index = i - warmup
                let id = UInt64(i)
                if index == 1 {
                    anchor = Mono.ns
                    measurement = anchor
                }
                let target = anchor + UInt64((measured ? index : i) - 1) * 1_000_000_000 / 60
                let now = Mono.ns
                if target > now { Thread.sleep(forTimeInterval: Double(target - now) / 1e9) }
                let raw = try source.frame(id: id)
                let image = bgra?.convert(raw) ?? raw
                trace.mark(.f1, id, at: raw.displayNS)
                trace.mark(.f2, id)
                trace.mark(.f3, id)
                let unit = try encoder.encode(image, forceIDR: i == 1 || force)
                trace.mark(.f4, id)
                force = false
                guard let config = encoder.config else { throw Fault.format }
                if config != lastConfig {
                    guard unit.sync else { throw Fault.format }
                    server.send(try Packet(.config, session: link.session, id: id, body: config.wire))
                    lastConfig = config
                }
                // Same 24 ms queue hold for the two policies. Only the deadline arm expires the late reference.
                let hold = measured && index % 60 == 30 && index + 2 <= frames
                let start = Mono.ns
                if hold { Thread.sleep(forTimeInterval: 0.024) }
                if !path.admits(ageNS: Mono.ns - start) {
                    expired += 1
                    lostAt = start
                    return
                }
                reply.withLock { $0 = Reply() }
                trace.mark(.f5, id)
                let packet = try Packet(.picture, session: link.session, id: id, body: unit.payload(sequence: id))
                guard server.send(packet, completion: { [trace] in trace.mark(.f6, id) }) else { throw Fault.transport }
                guard done.wait(timeout: .now() + 3) == .success else {
                    throw CheckError("ACK at \(label) \(spec.mbps) frame \(id)")
                }
                let result = reply.snapshot
                try require(result.ack == id, "ACK mismatch")
                if measured { bytes += unit.bytes.count }
                if result.refresh {
                    force = true
                    requests += 1
                }
                guard let out = result.pixel else {
                    if measured { skipped += 1 }
                    return
                }
                let verified = try Fidelity.readIDs(out.pixel)
                try require(verified.frame == id && out.id > last && out.id == id, "matrix ID order at \(index)")
                last = out.id
                guard measured else { return }
                if let loss = lostAt {
                    try require(unit.sync, "prediction leak")
                    recovered += 1
                    repairs.append(Double(Mono.ns - loss) / 1e6)
                    lostAt = nil
                }
                decoded += 1
                maxPatch = max(maxPatch, verified.patchMax)
                if result.sent { submitted += 1 }
                if index % 30 == 15 || (frames < 15 && index == frames) {
                    samples.append(try Fidelity(source: raw.pixel, decoded: out.pixel))
                }
            }
        }
        let scheduledEnd = measurement + UInt64(frames) * 1_000_000_000 / 60
        let finish = Mono.ns
        let elapsed = Double(max(finish, scheduledEnd) - measurement) / 1e9
        try require(
            decoded + skipped + expired == frames && recovered == expired && !samples.isEmpty, "matrix accounting")
        try require(maxPatch <= 16, "patch error exceeded 16 levels")
        try require(submitted > 0 && trace.total(.f11) == 0, "renderer submission")
        let records = trace.samples
        var map = [UInt64: [Stage: UInt64]]()
        for sample in records {
            guard let id = sample.frame, id > warmup else { continue }
            map[id, default: [:]][sample.stage] = sample.ns
        }
        var timings = [String: Metrics]()
        for (a, b) in [
            (Stage.f1, Stage.f2), (.f2, .f3), (.f3, .f4), (.f4, .f5), (.f5, .f6), (.f5, .f7), (.f7, .f8), (.f8, .f9),
            (.f9, .f10), (.f1, .f10),
        ] {
            let values = map.values.compactMap { times -> Double? in
                guard let x = times[a], let y = times[b], y >= x else { return nil }
                return Double(y - x) / 1e6
            }
            timings["\(a.rawValue)-\(b.rawValue)"] = Metrics(values)
        }
        timings["recovery"] = Metrics(repairs)
        let timestamps = map.values.compactMap { $0[.f10] }.sorted()
        timings["submitGap"] = Metrics(zip(timestamps.dropFirst(), timestamps).map { Double($0 - $1) / 1e6 })
        let n = Double(samples.count)
        try link.teardown()
        return TrialResult(
            profile: label, renderer: renderer.rawValue, path: path.rawValue,
            hardwareEncode: encoder.hardware.map(String.init) ?? "unknown",
            hardwareDecode: decoder?.hardware.map(String.init) ?? "unknown",
            target: spec.mbps, frames: frames, warmup: warmup, decoded: decoded, submitted: submitted, expired: expired,
            skipped: skipped, requests: requests, recovered: recovered,
            durationMS: elapsed * 1000, actualMbps: Double(bytes) * 8 / elapsed / 1e6,
            uniqueFPS: Double(submitted) / elapsed, decodeFPS: Double(decoded) / elapsed,
            psnr: samples.map(\.psnrDB).reduce(0, +) / n, ssim: samples.map(\.ssim).reduce(0, +) / n,
            edge: samples.map(\.edgeMAE).reduce(0, +) / n,
            samples: samples.count, maxPatch: maxPatch, timings: timings, rttMS: (link.clock.snapshot?.rttNS ?? 0) / 1e6
        )
    }
    deinit { link.stop() }
}

public enum Matrix {
    public static func run(frames: Int, smoke: Bool = false, resume: Bool = false) throws {
        guard (35...3600).contains(frames) else { throw Fault.bounds }
        let path = URL(fileURLWithPath: smoke ? ".build/smoke.jsonl" : ".build/matrix.jsonl")
        var completed = [TrialResult]()
        if resume {
            completed = try Data(contentsOf: path).split(separator: 10).map {
                try JSONDecoder().decode(TrialResult.self, from: Data($0))
            }
        } else {
            try Data().write(to: path, options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var cases = [(Int, Int, RenderPath, DeliveryMode)]()
        for rate in (smoke ? [6] : VideoSpec.ladder) {
            for index in 0...4 {
                for renderer in RenderPath.allCases {
                    for policy in DeliveryMode.allCases { cases.append((index, rate, renderer, policy)) }
                }
            }
        }
        // A fixed permutation interleaves codecs, rates and policies across the run.
        for i in cases.indices {
            let (index, rate, renderer, policy) = cases[(i * 37 + 3) % cases.count]
            if i < completed.count {
                let row = completed[i]
                guard row.frames == frames, row.target == rate, row.renderer == renderer.rawValue,
                    row.path == policy.rawValue, row.profile == "E\(index+1)"
                else { throw Fault.validation }
                continue
            }
            try autoreleasepool {
                let trial = try Trial(
                    index: index, mbps: rate, path: policy, renderer: renderer, warmup: smoke ? 5 : 30, frames: frames)
                let row = try trial.run()
                var data = try encoder.encode(row)
                data.append(10)
                try handle.write(contentsOf: data)
                print(
                    "[\(i+1)/\(cases.count)] \(row.profile) \(rate) \(renderer.rawValue) \(policy.rawValue) \(row.submitted)/\(frames) frames \(String(format:"%.2f",row.uniqueFPS)) fps, \(String(format:"%.2f",row.psnr)) dB"
                )
                fflush(stdout)
            }
        }
    }
}
#endif
