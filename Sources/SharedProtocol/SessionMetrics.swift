import Foundation

public enum SessionRole: String, Sendable { case host, viewer }
public enum SessionCutoff: String, Sendable {
    case local, expired, disconnect, permission, locked, sleep, userSwitch, stop, deviceRemoved, background, geometry,
        failed
}

public enum SessionIssue: Equatable, Sendable {
    case fault(Fault)
    case cutoff(SessionCutoff)
    case gpu, noPresentationTime, renderer, decoder, release, noDisplayTime, hidden, drawable, trace
    public var code: String {
        switch self {
        case .fault(let fault): return fault.rawValue
        case .cutoff(let reason): return reason.rawValue
        case .gpu: return "gpu"
        case .noPresentationTime: return "noPresentationTime"
        case .renderer: return "renderer"
        case .decoder: return "decoder"
        case .release: return "releaseFailed"
        case .noDisplayTime: return "noDisplayTime"
        case .hidden: return "occluded"
        case .drawable: return "drawableTimeout"
        case .trace: return "traceIncomplete"
        }
    }
}

public enum IntervalMetric: String, CaseIterable, Sendable {
    case rtt = "RTT"
    case source = "Source → present (estimate)"
    case capture = "Capture F1–F2"
    case queue = "Handoff F2–F3"
    case encode = "Encode F3–F4"
    case package = "Package F4–F5"
    case send = "Send F5–F6"
    case parse = "Receive F7–F8"
    case decode = "Decode F8–F9"
    case render = "Render F9–F10"
    case present = "Presentation F10–F11"
    case local = "Viewer F7–F11"
}

/// Nearest rank, as in Scripts/analyze.py. Durations are monotonic nanoseconds
/// until readout. Sorting happens on a snapshot, outside the hot path and lock.
public struct Percentiles: Equatable, Sendable {
    public let count: Int, median: Double, p95: Double, p99: Double
    init?(_ values: [UInt64]) {
        guard !values.isEmpty else { return nil }
        let ordered = values.sorted()
        func ms(_ p: Int) -> Double { Double(ordered[(p * ordered.count - 1) / 100]) / 1e6 }
        count = ordered.count
        median = ms(50)
        p95 = ms(95)
        p99 = ms(99)
    }
}

public struct SessionSnapshot: Sendable {
    public let role: SessionRole, seconds: UInt64
    public let spec: VideoSpec?, host: HostCounters?, viewer: ViewerCounters?
    public let sourceFPS: Double?, metalFPS: Double?
    public let issues: [SessionIssue]
    public let features: FeatureStatistics
    public let quality: QualityStatus?
    public let pipeline: PipelineReadings
    public let videoKbps: Int?
    public let path: PathStatistics?
    public let route: TransportRoute?
    public let audio: AudioSnapshot?
    fileprivate let samples: [IntervalMetric: Series]
    public func latency(_ metric: IntervalMetric) -> Percentiles? {
        guard let series = samples[metric] else { return nil }
        return Percentiles(series.values)
    }
}

private struct Series: Sendable {
    var values = [UInt64]()
    private var cursor = 0
    mutating func add(_ ns: UInt64) {
        if values.count < 300 {
            values.append(ns)
        } else {
            values[cursor] = ns
            cursor = (cursor + 1) % 300
        }
    }
}

/// O(1) work per event. No pixel buffers, wire bodies, actions, user text or
/// identifiers from pairing are retained. Frame slots expire by replacement.
public final class SessionMetrics: @unchecked Sendable {
    public let features = FeatureMeter()
    private struct Frame {
        var id: UInt64 = 0, previous: Stage?, time: UInt64 = 0
        var source: UInt64?, received: UInt64?, decoded: UInt64?
        var presented = false, displayGeneration: UInt64 = 0
    }
    private struct State {
        var start: UInt64?
        var spec: VideoSpec?
        var host = HostCounters(), viewer = ViewerCounters()
        var peerHost: HostCounters?, peerViewer: ViewerCounters?
        var peerTime: UInt64?, lastEcho: UInt64?, sourceFPS: Double?
        var issues = [SessionIssue]()
        var samples = [IntervalMetric: Series]()
        var frames = Array(repeating: Frame(), count: 256)
        var shown = Series()
        var displayGeneration: UInt64 = 0
        mutating func issue(_ value: SessionIssue) {
            if issues.last == value { return }
            if issues.count == 6 { issues.removeFirst() }
            issues.append(value)
        }
        mutating func timing(_ metric: IntervalMetric, from: UInt64?, to: UInt64) {
            guard let from, to >= from, to - from <= 30_000_000_000 else { return }
            samples[metric, default: Series()].add(to - from)
        }
        mutating func mark(_ stage: Stage, id: UInt64, at now: UInt64) {
            let index = Int(id % UInt64(frames.count))
            var frame = frames[index]
            if frame.id != id {
                guard stage == .f1 || stage == .f2 || stage == .f7 else { return }
                frame = Frame(id: id)
            }
            switch stage {
            case .f1: break
            case .f2:
                if frame.previous == .f1 { timing(.capture, from: frame.time, to: now) }
            case .f3:
                if frame.previous == .f2 { timing(.queue, from: frame.time, to: now) }
            case .f4:
                if frame.previous == .f3 { timing(.encode, from: frame.time, to: now) }
            case .f5:
                if frame.previous == .f4 { timing(.package, from: frame.time, to: now) }
            case .f6:
                guard frame.previous == .f5 else { return }
                timing(.send, from: frame.time, to: now)
            case .f7: frame.received = now
            case .f8: timing(.parse, from: frame.received, to: now)
            case .f9:
                if frame.previous == .f8 { timing(.decode, from: frame.time, to: now) }
                frame.decoded = now
            case .f10:
                guard !frame.presented else { return }
                frame.displayGeneration = displayGeneration
            case .f11:
                guard !frame.presented, frame.previous == .f10, now > 0, let decoded = frame.decoded else { return }
                frame.presented = true
                viewer.presented += 1
                shown.add(now)
                // Older in-flight images still count as shown, but must not
                // contaminate latency samples for a newly selected mode.
                guard frame.displayGeneration == displayGeneration else {
                    frames[index] = frame
                    return
                }
                timing(.render, from: decoded, to: frame.time)
                timing(.present, from: frame.time, to: now)
                timing(.local, from: frame.received, to: now)
                timing(.source, from: frame.source, to: now)
            default: return
            }
            frame.previous = stage
            frame.time = now
            frames[index] = frame
        }
    }
    private let state = Locked(State())
    public init() {}
    public func begin(at now: UInt64 = Mono.ns) {
        state.withLock { if $0.start == nil { $0.start = now } }
    }
    public func configure(_ spec: VideoSpec, capture: CaptureKind? = nil) {
        state.withLock {
            $0.spec = spec
            if let capture { $0.host.capture = capture }
        }
    }
    public func setDisplay(_ display: DisplayMode) {
        state.withLock { s in
            guard s.viewer.display != display else { return }
            s.viewer.display = display
            s.displayGeneration &+= 1
            for metric in [IntervalMetric.source, .render, .present, .local] {
                s.samples[metric] = nil
            }
        }
    }
    public func setEncoder(_ hardware: Bool?) { state.withLock { $0.host.hardware = hardware } }
    public func setDecoder(_ hardware: Bool?) { state.withLock { $0.viewer.hardware = hardware } }
    public func cleanup() { state.withLock { $0.host.cleanups += 1 } }
    public func issue(_ code: SessionIssue) { state.withLock { $0.issue(code) } }
    public func drop(_ role: SessionRole) {
        state.withLock {
            if role == .viewer { $0.viewer.dropped += 1 } else { $0.host.dropped += 1 }
        }
    }
    public var localHost: HostCounters { state.withLock { $0.host } }
    public var localViewer: ViewerCounters { state.withLock { $0.viewer } }

    func observe(_ stage: Stage, frame: UInt64?, count: Int?, time: UInt64) {
        switch stage {
        case .captured: state.withLock { $0.host.captured += 1 }
        case .encoded: state.withLock { $0.host.encoded += 1 }
        case .decoded: state.withLock { $0.viewer.decoded += 1 }
        case .failure:
            let codes: [SessionIssue] = [
                .gpu, .noPresentationTime, .renderer, .decoder, .release, .noDisplayTime, .hidden, .drawable,
            ]
            if let count, (1...codes.count).contains(count) { issue(codes[count - 1]) }
        case .f1, .f2, .f3, .f4, .f5, .f6, .f7, .f8, .f9, .f10, .f11:
            guard let frame else { return }
            state.withLock { $0.mark(stage, id: frame, at: time) }
        default: break
        }
    }
    /// The probe offset is host minus viewer. Never use a peer timestamp for
    /// pacing or authorization. Reject estimates outside a plausible interval.
    public func source(frame: UInt64, hostNS: UInt64, clock: ClockSample, received: UInt64) {
        let local = Double(hostNS) - clock.offsetNS
        guard local > 0, local < Double(UInt64.max), local <= Double(received),
            Double(received) - local <= 30e9
        else { return }
        state.withLock { s in
            let i = Int(frame % UInt64(s.frames.count))
            guard let echo = s.lastEcho, received >= echo, received - echo <= 1_500_000_000 else { return }
            if s.frames[i].id == frame { s.frames[i].source = UInt64(local) }
        }
    }
    public func receive(_ host: HostCounters, at hostTime: UInt64, clock: ClockSample, now: UInt64 = Mono.ns) {
        state.withLock { s in
            s.sourceFPS = nil
            if let previous = s.peerHost, let t = s.peerTime, hostTime > t,
                (100_000_000...3_000_000_000).contains(hostTime - t), host.captured >= previous.captured
            {
                let rate = Double(host.captured - previous.captured) * 1e9 / Double(hostTime - t)
                if rate <= 240 { s.sourceFPS = rate }
            }
            s.lastEcho = now
            s.peerHost = host
            s.peerTime = hostTime
            s.viewer.rttUS = UInt32(clock.rttNS / 1e3)
            s.samples[.rtt, default: Series()].add(UInt64(clock.rttNS))
        }
    }
    /// A viewer using the original probe does not relay its clock result.
    public func transportRTT(milliseconds: Double) {
        guard milliseconds > 0, milliseconds <= 30_000 else { return }
        state.withLock { $0.samples[.rtt, default: Series()].add(UInt64(milliseconds * 1e6)) }
    }
    public func receive(_ viewer: ViewerCounters) {
        state.withLock { s in
            s.peerViewer = viewer
            if let us = viewer.rttUS { s.samples[.rtt, default: Series()].add(UInt64(us) * 1000) }
        }
    }
    public func snapshot(for role: SessionRole, at now: UInt64 = Mono.ns) -> SessionSnapshot {
        let s = state.snapshot
        let elapsed = s.start.map { now - min(now, $0) } ?? 0
        let fresh = s.lastEcho.map { now >= $0 && now - $0 <= 1_500_000_000 } ?? false
        let shown = s.shown.values.lazy.filter { $0 <= now && now - $0 < 1_000_000_000 }.count
        return SessionSnapshot(
            role: role, seconds: elapsed / 1_000_000_000, spec: s.spec,
            host: role == .host ? s.host : s.peerHost, viewer: role == .viewer ? s.viewer : s.peerViewer,
            sourceFPS: fresh ? s.sourceFPS : nil,
            metalFPS: s.viewer.display.metal && elapsed >= 1_000_000_000 ? Double(shown) : nil,
            issues: s.issues, features: features.snapshot(for: role, at: now), quality: features.quality.snapshot,
            pipeline: features.readings(for: role, at: now),
            videoKbps: features.videoKbps(at: now), path: features.path.snapshot,
            route: features.path.transport?.route,
            audio: features.audio.snapshot(for: role), samples: s.samples)
    }
}
