import Foundation
import MediaCore
import SharedProtocol

public struct CheckError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
public func require(_ test: @autoclosure () -> Bool, _ context: String) throws {
    if !test() { throw CheckError(context) }
}
public func mustReject(_ label: String, _ work: () throws -> Void) throws {
    do { try work() } catch { return }
    throw CheckError("Unexpectedly accepted \(label)")
}

public enum MediaChecks {
    public static func lanBurstWindow() throws {
        let control = try VideoEncoder(VideoSpec())
        try require(control.readback.windowBytes == nil, "unexpected rate limit")
        for preset in [MediaPreset.h264Realtime, .hevcRealtime] {
            try checkLANWindow(VideoSpec(preset: preset))
        }
    }
    private static func checkLANWindow(_ spec: VideoSpec) throws {
        var tuning = EncoderTuning()
        tuning.limitNetworkBursts = true
        let source = try SyntheticFrameSource(spec)
        let encoder = try VideoEncoder(spec, tuning: tuning)
        var decoder: VideoDecoder?
        var peak = 0
        for id in UInt64(1)...125 {
            let unit = try encoder.encode(source.frame(id: id), forceIDR: id == 1)
            peak = max(peak, unit.bytes.count)
            guard let config = encoder.config else { throw Fault.format }
            if decoder?.config != config { decoder = try VideoDecoder(config) }
            guard let decoder else { throw Fault.hardware }
            let patches = try Fidelity.readIDs(decoder.decode(unit).pixel)
            try require(patches.frame == id && patches.patchMax <= 16, "LAN color or frame ID")
        }
        let readback = encoder.readback
        try require(readback.hardware == true && decoder?.hardware == true && peak > 0, "LAN video accelerator")
        // The optional property can be unsupported on another encoder. Its
        // readback must be accurate whenever it is returned.
        if let bytes = readback.windowBytes { try require(bytes == 375_000, "LAN window") }
    }

    public static func testDefault() throws {
        try roundTrip(VideoSpec(), frames: 8, trace: Trace(), paced: false)
    }
    public static func presetCoverage() throws {
        for preset in MediaPreset.allCases {
            for fullRange in [false, true] {
                let spec = try VideoSpec(preset: preset, fullRange: fullRange)
                do {
                    _ = try VideoEncoder(spec)
                } catch {
                    guard preset != .h264Realtime else { throw error }
                    print("Unavailable encoder \(preset.rawValue), verifying H.264 RealTime")
                    try roundTrip(VideoSpec(fullRange: fullRange), frames: 8, trace: Trace(), paced: false)
                    continue
                }
                try roundTrip(spec, frames: 12, trace: Trace(), paced: false)
            }
        }
    }

    public static func buffering() throws {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let seen = Locked([Int]())
        let worker = LatestWorker<Int>(label: "check.latest") { i in
            seen.withLock { $0.append(i) }
            if i == 1 {
                started.signal()
                _ = release.wait(timeout: .now() + 3)
            }
            if i == 1000 { finished.signal() }
        }
        worker.put(1)
        try require(started.wait(timeout: .now() + 1) == .success, "worker start")
        for i in 2...1000 { worker.put(i) }
        release.signal()
        try require(
            finished.wait(timeout: .now() + 1) == .success && worker.peak <= 2 && worker.replaced == 998
                && seen.snapshot == [1, 1000], "newest admission")
        worker.close()
        try mustReject("dimensions") { _ = try VideoSpec(width: 4096) }
        try mustReject("SPS at 4.1 for 1080p60") {
            _ = try VideoConfig(spec: VideoSpec(), parameterSets: [Data([103, 100, 0, 41]), Data([104, 1, 2])])
        }
    }
    @discardableResult
    public static func roundTrip(
        _ spec: VideoSpec, frames: Int, trace: Trace, hardware: Bool = true, paced: Bool = true
    ) throws -> Fidelity {
        let source = try SyntheticFrameSource(spec)
        let encoder = try VideoEncoder(spec, hardwareRequired: hardware)
        var decoder: VideoDecoder?
        var quality: Fidelity?
        var previous: UInt64 = 0
        var event: UInt64 = 0
        var retained = [RawFrame]()
        for i in 1...4 { retained.append(try source.frame(id: UInt64(i))) }
        try mustReject("source pool overflow") { _ = try source.frame(id: 5) }
        retained.removeAll()
        let origin = Mono.ns
        for i in 1...frames {
            if paced {
                let deadline = origin + UInt64(i - 1) * 1_000_000_000 / UInt64(spec.fps)
                let now = Mono.ns
                if deadline > now { Thread.sleep(forTimeInterval: Double(deadline - now) / 1e9) }
            }
            try autoreleasepool {
                let id = UInt64(i)
                if i % 20 == 1 {
                    event += 1
                    trace.mark(.i1, event: event)
                    trace.mark(.i2, event: event)
                    trace.mark(.i3, event: event)
                    source.input(eventID: event)
                    trace.mark(.i4, event: event)
                }
                let frame = try source.frame(id: id)
                trace.mark(.source, id)
                trace.mark(.f1, id, at: frame.displayNS)
                trace.mark(.f2, id)
                trace.mark(.captured, id)
                trace.mark(.f3, id)
                let force = i == 1 || i == frames / 2
                let unit = try encoder.encode(frame, forceIDR: force)
                trace.mark(.f4, id, count: unit.bytes.count)
                trace.mark(.encoded, id)
                if force { try require(unit.sync, "Missing forced IDR") }
                guard let config = encoder.config else { throw Fault.format }
                if decoder?.config != config { decoder = try VideoDecoder(config, hardwareRequired: hardware) }
                guard let decoder else { throw Fault.state }
                trace.mark(.f8, id)
                let out = try decoder.decode(unit)
                trace.mark(.f9, id, event: event)
                trace.mark(.decoded, id)

                let read = try Fidelity.readIDs(out.pixel)
                try require(read.frame == id && out.id > previous, "frame ID or order \(id) read \(read.frame)")
                try require(read.event == event && read.bright == (event % 2 == 1), "event patch \(id)")
                try require(read.patchMax <= 16, "color patch \(read.patchMax) at \(id)")
                previous = out.id
                if i == frames { quality = try Fidelity(source: frame.pixel, decoded: out.pixel) }
            }
        }
        for stage in [Stage.source, .f1, .f2, .f3, .f4, .f8, .f9, .encoded, .decoded] {
            try require(trace.total(stage) == frames, "trace \(stage.rawValue)")
        }
        try trace.flush()
        guard let quality else { throw Fault.missing }
        if hardware {
            try require(
                encoder.hardware != false && (encoder.hardware == true || spec.preset.lowLatency), "hardware encoder")
        }
        let elapsed = Double(Mono.ns - origin) / 1e9
        print(
            "\(spec.preset.rawValue) \(spec.width)x\(spec.height) range=\(spec.fullRange ? "full":"video") hwEnc=\(encoder.hardware.map(String.init) ?? "unknown") hwDec=\(decoder?.hardware.map(String.init) ?? "unknown") level=\(encoder.config?.level.map(String.init) ?? "-") frames=\(frames) elapsed=\(String(format:"%.3f",elapsed))s poolCap=5 PSNR=\(String(format:"%.2f",quality.psnrDB)) SSIM=\(String(format:"%.4f",quality.ssim)) patch=\(quality.patchMax)"
        )
        return quality
    }
}
