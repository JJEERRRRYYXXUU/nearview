#if os(macOS)
import SharedProtocol

public enum QualityProfile: Sendable {
    case balanced, textPriority, dataSaver
}

/// Do not change ScreenCaptureKit timing for pointer activity or a transient
/// change in delivery. Require sustained path pressure and separate recovery
/// thresholds. The selected display, codec and dimensions always stay fixed.
struct CaptureCadence {
    private var reduced = false
    private var since: UInt64?
    mutating func update(fps: Int, wan: Bool, kbps: Int, at now: UInt64) -> Int {
        guard wan, fps > 30 else { self = Self(); return fps }
        if reduced ? kbps >= 4000 : kbps < 3000 {
            let start = since ?? now
            since = start
            let dwell: UInt64 = reduced ? 1_000_000_000 : 300_000_000
            if now - min(now, start) >= dwell {
                reduced.toggle()
                since = nil
            }
        } else { since = nil }
        return reduced ? 30 : fps
    }
}

/// On iroh an application completion can run late for a single scheduling
/// interval. Do not feed a new congestion signal for every capture that sees
/// the same busy writer. Path RTT, loss and thermal signals are independent.
struct WritePressure {
    private var late: (frame: UInt64, time: UInt64)?
    private var charged: UInt64?
    mutating func excess(frame: UInt64?, overdueMS: Double, at now: UInt64) -> Double {
        guard let frame, frame != charged, overdueMS >= 16 else { return 0 }
        let prior = late
        let repeated = prior.map { $0.frame != frame && now - min(now, $0.time) < 400_000_000 } ?? false
        if prior?.frame != frame { late = (frame, now) }
        // One watchdog interval past the paced deadline is sufficient
        // even without a second write. Keep admission closed throughout.
        guard repeated || overdueMS >= 50 else { return 0 }
        charged = frame
        return overdueMS
    }
}

/// Monotonic host time only. Dirty frames arm a single refinement. Input can
/// end an idle interval, but cannot authorize re-encoding unchanged pixels.
struct VideoCadence {
    enum Action { case wait, refine, idle }
    static let dwellNS: UInt64 = 180_000_000
    private var latest: UInt64?
    private var needsRefinement = false
    private(set) var idle = false
    private let refines: Bool, savesPower: Bool
    var caches: Bool { refines || savesPower }
    init(profile: QualityProfile = .balanced, features: Capabilities = []) {
        refines = profile != .dataSaver && features.contains(.staticTextRefineV1)
        savesPower = features.contains(.idlePowerSaveV1)
    }
    /// True only for the start of a new active interval.
    mutating func activity(dirty: Bool, at now: UInt64) -> Bool {
        guard dirty || latest != nil else { return false }
        let woke = idle || latest == nil
        idle = false
        latest = max(now, latest ?? 0)
        if dirty { needsRefinement = refines }
        return woke
    }
    func due(at now: UInt64) -> Action {
        guard !idle, let latest, now >= latest, now - latest >= Self.dwellNS else { return .wait }
        if needsRefinement { return .refine }
        return savesPower ? .idle : .wait
    }
    mutating func refined() { needsRefinement = false }
    mutating func enterIdle() { idle = true }
}
#endif
