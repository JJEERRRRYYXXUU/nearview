#if os(macOS)
import CoreVideo
import Foundation
import MediaCore
import SharedProtocol

/// Track repeated missed frame deadlines only during actual interaction.
/// Do not confuse the path's base RTT or a single cold IDR with backpressure.
struct MotionBudget {
    private(set) var lastInput: UInt64?
    private var continuous = false
    private var late = 0
    private var until: UInt64 = 0
    mutating func input(at now: UInt64) {
        continuous = lastInput.map { now >= $0 && now - $0 <= Self.hold } ?? false
        lastInput = now
        if continuous && until > now { until = now &+ Self.hold }
    }
    // Bridge one reliable retransmission without oscillating between IDRs.
    static let hold: UInt64 = 110_000_000
    mutating func endDrag() {
        continuous = false
        lastInput = nil
        late = 0
        until = 0
    }
    mutating func observe(costNS: UInt64, fps: Int, at now: UInt64) {
        guard continuous, let lastInput, now >= lastInput, now - lastInput <= Self.hold else { late = 0; return }
        if costNS > 1_000_000_000 / UInt64(max(1, fps)) {
            late = min(late + 1, 5)
            if late >= 2 { until = lastInput &+ Self.hold }
        } else { late = max(0, late - 1) }
    }
    func constrained(at now: UInt64) -> Bool { now < until }
    func rate(_ kbps: Int, preset: ViewingQuality, at now: UInt64) -> Int {
        guard constrained(at: now) else { return kbps }
        let percent = preset == .sharpText ? 85 : (preset == .balanced ? 75 : 65)
        return min(kbps, max(WANBudget.floorKbps, kbps * percent / 100))
    }
    func cadence(_ fps: Int, wan: Bool, kbps: Int, at now: UInt64) -> Int {
        wan && (constrained(at: now) || kbps < 3000) ? min(fps, 30) : fps
    }
}

/// A separate prediction chain avoids repeatedly reallocating the full
/// encoder. The native still buffer is never replaced with a scaled copy.
final class MotionEncoder {
    let encoder: VideoEncoder
    let scaler: DisplayScaler
    private var kbps: Int
    init(size: PixelSize, base: VideoSpec, format: OSType, kbps: Int, wan: Bool, lowLatency: Bool) throws {
        let preset: MediaPreset
        if base.preset.hevc { preset = lowLatency ? .hevcLowLatency : .hevcRealtime }
        else { preset = lowLatency ? .h264LowLatency : .h264Realtime }
        let spec = try VideoSpec(width: size.width, height: size.height, fps: base.fps,
                                 mbps: base.mbps, preset: preset, fullRange: base.fullRange)
        scaler = try DisplayScaler(spec, format: format)
        var tuning = EncoderTuning(zeroDelay: true)
        tuning.motion = lowLatency
        tuning.limitNetworkBursts = true
        tuning.wanBudget = wan ? WANBudget(kbps: kbps) : nil
        encoder = try VideoEncoder(spec, tuning: tuning)
        self.kbps = wan ? kbps : base.mbps * 1000
    }
    func convert(_ frame: RawFrame, kbps: Int, wan: Bool) throws -> RawFrame? {
        if self.kbps != kbps {
            try encoder.setTarget(kbps: kbps, wan: wan)
            self.kbps = kbps
        }
        guard let image = try scaler.convert(frame.pixel) else { return nil }
        return RawFrame(id: frame.id, pixel: image, displayNS: frame.displayNS)
    }
}
#endif
