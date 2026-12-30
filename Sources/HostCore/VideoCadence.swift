#if os(macOS)
import SharedProtocol

public enum QualityProfile: Sendable {
    case balanced, textPriority, dataSaver
}

/// Monotonic host time only. Dirty frames arm a single refinement. Input can
/// end an idle interval, but cannot authorize re-encoding unchanged pixels.
struct VideoCadence {
    enum Action { case wait, refine, idle }
    static let dwellNS: UInt64 = 180_000_000
    // A scaled gesture already paid for a native IDR. Leave time within
    // the settle interval for the final paced residual to reach the viewer.
    static let restoredDwellNS: UInt64 = 135_000_000
    var restoredDeadline: UInt64? {
        guard needsRefinement, let latest else { return nil }
        return latest &+ Self.restoredDwellNS
    }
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
    func due(at now: UInt64, restored: Bool = false) -> Action {
        let dwell = restored && needsRefinement ? Self.restoredDwellNS : Self.dwellNS
        guard !idle, let latest, now >= latest, now - latest >= dwell else { return .wait }
        if needsRefinement { return .refine }
        return savesPower ? .idle : .wait
    }
    mutating func refined() { needsRefinement = false }
    mutating func enterIdle() { idle = true }
}
#endif
