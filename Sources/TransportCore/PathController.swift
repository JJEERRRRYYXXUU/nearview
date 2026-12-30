import Foundation
import SharedProtocol

/// All times use a single monotonic endpoint clock. Do not subtract a remote
/// timestamp from a local one. Keep one minimum per second for twenty seconds.
public struct PathEstimator {
    private struct Bin { var second: UInt64, minimum: Double }
    private var bins = [Bin]()
    private var last: UInt64?, highSince: UInt64?, clearSince: UInt64?
    private var overlay: Bool
    private let loopback: Bool
    public private(set) var link: LinkClass
    public private(set) var minimum = 0.0, smoothed = 0.0, latest = 0.0, jitter = 0.0
    public var queueDelay: Double { max(0, smoothed - minimum) }
    public init(overlay: Bool, loopback: Bool = false) {
        self.overlay = overlay
        self.loopback = loopback
        link = overlay ? .wan : .lan
    }
    public mutating func requireOverlay() {
        overlay = true
        link = .wan
    }
    @discardableResult
    public mutating func record(_ ms: Double, at now: UInt64) -> Bool {
        guard ms.isFinite, ms > 0, ms <= 30_000, last.map({ now >= $0 }) ?? true else { return false }
        let second = now / 1_000_000_000
        while let first = bins.first, second - first.second >= 20 { bins.removeFirst() }
        if bins.isEmpty {
            latest = 0
            jitter = 0
            highSince = nil
            clearSince = nil
        }
        if bins.last?.second == second {
            let i = bins.count - 1
            bins[i].minimum = min(bins[i].minimum, ms)
        } else {
            bins.append(Bin(second: second, minimum: ms))
        }
        minimum = bins.reduce(ms) { min($0, $1.minimum) }
        if latest > 0 {
            let delta = min(100, abs(ms - latest))
            jitter += (delta - jitter) / 8
            smoothed = max(minimum, smoothed + (ms - smoothed) / 5)
        } else {
            smoothed = ms
        }
        latest = ms
        last = now
        // A local decode stall can delay probes sharing a video queue.
        // An explicitly exercised overlay still takes precedence in the lab.
        guard !overlay, !loopback else { return true }
        if ms >= 18 && (smoothed >= 18 || jitter > 9) {
            if highSince == nil { highSince = now }
            if minimum >= 28 || now - (highSince ?? now) >= 120_000_000 { link = .wan }
        } else {
            highSince = nil
        }
        if minimum < 10 && smoothed < 12 && jitter < 5 {
            if clearSince == nil { clearSince = now }
            if now - (clearSince ?? now) >= 2_000_000_000 { link = .lan }
        } else {
            clearSince = nil
        }
        return true
    }
    /// Preserve the selected path's twenty-second minimum across the
    /// bridge. A relay-to-UDP migration starts a new delay history.
    public mutating func apply(_ path: TransportSample, at now: UInt64) {
        let newClass: LinkClass = path.route == .lan ? .lan : .wan
        if link != newClass { self = PathEstimator(overlay: newClass == .wan) }
        let delta = latest > 0 ? min(100, abs(path.rttMS - latest)) : 0
        jitter += (delta - jitter) / 8
        latest = path.rttMS
        minimum = path.minimumMS
        smoothed = path.minimumMS + path.queueMS
        last = now
    }
    public func statistics(kbps: Int = 0) -> PathStatistics {
        func us(_ value: Double) -> UInt32 { value == 0 ? 0 : max(1, UInt32((value * 1000).rounded())) }
        // Only locally measured and bounded samples enter this conversion.
        return try! PathStatistics(
            link: link, targetKbps: kbps, latestUS: us(latest),
            minimumUS: us(minimum), smoothedUS: us(smoothed), jitterUS: us(jitter))
    }
}

/// Path policy is independent of the transport, encoder and user interface.
/// LAN retains the original controller and preset ladder.
public struct PathController {
    public private(set) var rtt: PathEstimator
    private var home: BitrateController
    private var ceiling: Int
    private let fps: Int
    public private(set) var targetKbps: Int
    private var backoff: UInt64?, clear: UInt64?, lastSignal: UInt64?
    private var selectedRoute: TransportRoute?
    private var lastVideoSample: UInt64 = 0
    private var elevatedSince: UInt64?, congested = false
    private var lastQueue = 0.0, gradient = 0.0, noise = 0.0
    public init(ceilingMbps: Int, overlay: Bool, fps: Int = 60, loopback: Bool = false) {
        self.fps = fps == 30 ? 30 : 60
        rtt = PathEstimator(overlay: overlay, loopback: loopback)
        home = BitrateController(ceiling: ceilingMbps)
        ceiling = min(WANBudget.ceilingKbps, home.ceiling * 1000)
        targetKbps = overlay ? min(ceiling, WANBudget.initialKbps) : home.ceiling * 1000
    }
    public var budget: WANBudget? { rtt.link == .wan ? WANBudget(kbps: targetKbps) : nil }
    public var statistics: PathStatistics { rtt.statistics(kbps: targetKbps) }

    /// A viewer preference can reduce the owner ceiling. Preserve measured
    /// delay, route, pace and any active congestion backoff across changes.
    public mutating func setCeiling(_ mbps: Int) {
        guard home.ceiling != mbps else { return }
        home = BitrateController(ceiling: mbps)
        ceiling = min(WANBudget.ceilingKbps, home.ceiling * 1000)
        if rtt.link == .lan {
            targetKbps = home.ceiling * 1000
        } else {
            let start = backoff == nil ? WANBudget.initialKbps : 0
            targetKbps = min(ceiling, max(start, targetKbps))
        }
    }
    public mutating func requireOverlay() {
        if rtt.link != .wan { targetKbps = min(ceiling, WANBudget.initialKbps) }
        rtt.requireOverlay()
    }
    public mutating func sample(_ path: TransportSample, at now: UInt64, active: Bool = true,
                                videoSent: Bool = true) {
        if selectedRoute != path.route {
            self = PathController(ceilingMbps: home.ceiling, overlay: path.route != .lan, fps: fps)
            selectedRoute = path.route
        } else if !videoSent {
            // The bridge retains the last RTT during control-only intervals.
            // Never count a cached reading as new congestion or spare capacity.
            // After a quiet probe interval, allow the one bounded still pass
            // once the flight has drained. Keep the actual rate and telemetry.
            clear = nil
            if now - min(now, lastVideoSample) >= 400_000_000 {
                elevatedSince = nil
                congested = false
            }
            return
        }
        lastVideoSample = now
        rtt.apply(path, at: now)
        guard rtt.link == .wan else { return }
        adapt(at: now, active: active, changed: false, loss: path.loss)
    }
    /// Apply every *new* RTT observation once. A stationary high floor by
    /// itself means distance, not a queue. Do not repeatedly smooth stale RTTs.
    public mutating func sample(_ ms: Double, at now: UInt64, active: Bool = true) {
        let previous = rtt.link
        guard rtt.record(ms, at: now) else { return }
        if previous != rtt.link {
            clear = nil
            backoff = nil
            elevatedSince = nil
            congested = false
            lastQueue = 0
            gradient = 0
            home = BitrateController(ceiling: home.ceiling)
            targetKbps = rtt.link == .wan ? min(ceiling, WANBudget.initialKbps) : home.ceiling * 1000
        }
        adapt(at: now, active: active, changed: previous != rtt.link)
    }
    private mutating func adapt(at now: UInt64, active: Bool, changed: Bool, loss: Double = 0) {
        // A 20-second minimum is often a jitter trough. Track variation separately
        // from the observable queue. A spike must survive a second, distinct
        // observation before delay alone can cut the rate or defer a still.
        noise = changed ? 0 : max(noise * 0.965, min(36, rtt.jitter * 2.25))
        let delay = rtt.queueDelay
        gradient = 0.65 * gradient + 0.35 * (delay - lastQueue)
        lastQueue = delay
        guard rtt.link == .wan else { return }
        let raw = rtt.latest - rtt.minimum
        let elevated = raw > max(noise + 16, noise * 1.7) && (inflation >= 16 || (gradient > 2.5 && inflation >= 10))
        if elevated {
            if elevatedSince == nil { elevatedSince = now }
            congested = now - min(now, elevatedSince ?? now) >= 35_000_000
        } else {
            elevatedSince = nil
            congested = false
        }
        update(at: now, active: active, canProbe: true, loss: loss)
    }
    /// An ACK is expected after propagation and intentional pacing. Charge
    /// only the excess or an overdue local write to transport backpressure.
    public func backlog(waitingMS: Double, overdueMS: Double, fallbackRTT: Double) -> Double {
        let baseline = rtt.minimum > 0 ? rtt.minimum + min(50, noise * 1.75) : 100
        return max(0, overdueMS, waitingMS - (rtt.link == .lan ? fallbackRTT : baseline))
    }
    /// Cross-layer signals may request a reduction between RTT samples.
    public mutating func pressure(_ feedback: Feedback, at now: UInt64) {
        if rtt.link == .lan {
            targetKbps = 1000 * home.observe(feedback, at: now)
        } else {
            update(
                at: now, active: true, canProbe: false, age: feedback.ageMS, loss: feedback.loss, heat: feedback.thermal
            )
        }
    }
    private var inflation: Double { max(0, rtt.queueDelay - noise) }
    private mutating func update(
        at now: UInt64, active: Bool, canProbe: Bool, age: Double = 0,
        loss: Double = 0, heat: Int = 0
    ) {
        guard lastSignal.map({ now >= $0 }) ?? true else { return }
        lastSignal = now
        guard active else {
            clear = nil
            return
        }
        let severe = age >= 35 || (canProbe && congested && inflation >= 36) || heat >= 3 || loss >= 0.06
        if severe || (canProbe && congested) || age >= 16 || heat >= 2 || loss >= 0.018 {
            clear = nil
            let hold = UInt64(min(240, max(75, rtt.smoothed + 15)) * 1e6)
            if let backoff, now - backoff < hold { return }
            targetKbps = max(WANBudget.floorKbps, targetKbps * (severe ? 50 : 64) / 100 / 25 * 25)
            backoff = now
        } else if elevatedSince != nil || age >= 10 || loss >= 0.005 {
            clear = nil
        } else if canProbe {
            if let backoff, now - backoff < 600_000_000 { return }
            guard let start = clear else {
                clear = now
                return
            }
            if now - start >= 400_000_000 {
                targetKbps = min(ceiling, targetKbps + max(250, targetKbps / 300 * 25))
                clear = now
            }
        }
    }
    public var allowsRefinement: Bool { rtt.link == .lan || !congested }
    /// Reserve space for a typical next picture. A lone sync
    /// picture can still use its paced IDR budget without a second queue.
    public mutating func canSend(inFlightBytes: Int) -> Bool {
        guard inFlightBytes >= 0 else { return false }
        // A broad jitter envelope (at least 1.5 times the backoff threshold)
        // can fill a flight even on an empty path. Use excess delay for the
        // probe veto there. Keep the byte, frame and ACK-age caps unchanged.
        let probeDelay = noise >= 24 ? inflation : rtt.queueDelay
        if inFlightBytes > 0, probeDelay > 4,
            inFlightBytes > 40 * WANBudget.payload - targetKbps * 1500 / (8 * fps) { clear = nil }
        if inFlightBytes == 0 || inFlightBytes <= WANBudget(kbps: targetKbps).flightBytes - targetKbps * 1000 / (8 * fps) { return true }
        // Probing higher while the byte window is full trades FPS for size.
        if probeDelay > 3 { clear = nil }
        return false
    }
    /// Admission is a function of the video path alone. Never use input
    /// permission, pointer rate or cursor feedback to choose a video mode.
    public mutating func admitVideo(pending: Int, bytes: Int, backlog: Double,
                                    pacer: inout VideoPacer, at now: UInt64, sync: Bool) -> Bool {
        guard pending < sendLimit else { return false }
        guard let budget else { return true }
        return backlog < 35 && canSend(inFlightBytes: bytes)
            && pacer.available(budget, at: now, recovery: sync) && (!sync || pending == 0)
    }

    /// Keep the bandwidth estimator separate from live frame admission.
    /// Even if QUIC accepted a write before packetization, at most two
    /// unacknowledged pictures can occupy the transport for this viewer.
    public var sendLimit: Int { min(2, flightLimit) }
    public var flightLimit: Int {
        guard rtt.link == .wan else { return 3 }
        if inflation >= 35 { return 1 }
        if inflation >= 16 { return 2 }
        let cap = rtt.minimum < 40 ? 3 : 5
        return max(2, min(cap, Int(ceil((rtt.minimum + noise + 6) * Double(fps) / 1000))))
    }
}

/// Charge the actual coded bytes before handing them to QUIC. Retain no
/// encoded queue. Only the latest unencoded capture can wait for a permit.
public struct VideoPacer {
    private var next: UInt64 = 0, drainUntil: UInt64 = 0
    private var history: [(at: UInt64, bytes: Int)] = []
    public init() {}
    public mutating func remaining(_ budget: WANBudget, at now: UInt64) -> Int {
        history.removeAll { now >= $0.at && now - $0.at >= 100_000_000 }
        return max(0, budget.windowBytes - history.reduce(0) { $0 + $1.bytes })
    }
    public mutating func available(_ budget: WANBudget, at now: UInt64, recovery: Bool = false) -> Bool {
        // Leave full headroom for a recovery IDR and its first residual.
        // Otherwise a correct reference can itself force another recovery.
        guard now >= drainUntil, now &+ budget.durationNS(bytes: WANBudget.payload) >= next else { return false }
        let free = remaining(budget, at: now)
        return recovery ? free == budget.windowBytes : free >= max(WANBudget.payload, budget.kbps * 2)
    }
    /// Earliest time a variable-size predicted picture fits the rolling
    /// window. The history is ordered and bounded to the last 100 ms.
    public mutating func creditTime(bytes: Int, budget: WANBudget, at now: UInt64) -> UInt64? {
        guard bytes > 0, bytes <= min(budget.pictureBytes, budget.windowBytes) else { return nil }
        _ = remaining(budget, at: now)
        var total = history.reduce(bytes) { $0 + $1.bytes }
        if total <= budget.windowBytes { return now }
        for entry in history {
            total -= entry.bytes
            if total <= budget.windowBytes { return entry.at + 100_000_000 }
        }
        return nil
    }
    public mutating func charge(_ bytes: Int, budget: WANBudget, at now: UInt64, sync: Bool = false) -> Bool {
        let free = remaining(budget, at: now)
        guard bytes > 0, bytes <= budget.pictureBytes,
            bytes <= free || (sync && now >= next && free == budget.windowBytes)
        else { return false }
        next = max(now, next) &+ budget.durationNS(bytes: bytes)
        if sync && bytes > budget.windowBytes / 4 { drainUntil = now &+ 100_000_000 }
        history.append((now, bytes))
        return true
    }
}
