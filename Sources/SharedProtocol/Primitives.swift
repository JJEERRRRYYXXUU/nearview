import Foundation
import QuartzCore

public enum Fault: String, Error, Equatable, Sendable {
    case bounds, stale, malformed, format, unsupported, timeout, closed, missing, unauthorized, capacity, hardware,
        transport, session, state, validation, localNetworkDenied, hostStopped
}

public enum MediaPreset: String, CaseIterable, Codable, Sendable {
    case h264Realtime = "h264_realtime"
    case h264LowLatency = "h264_low_latency"
    case hevcRealtime = "hevc_realtime"
    case hevcLowLatency = "hevc_low_latency"
    public var hevc: Bool { self == .hevcRealtime || self == .hevcLowLatency }
    public var lowLatency: Bool { self == .hevcLowLatency || self == .h264LowLatency }
}

public struct VideoSpec: Equatable, Sendable {
    public static let ladder = [6, 10, 15, 20, 30]
    public let width: Int, height: Int, fps: Int, mbps: Int
    public let preset: MediaPreset
    public let fullRange: Bool
    public init(
        width: Int = 1920, height: Int = 1080, fps: Int = 60, mbps: Int = 15, preset: MediaPreset = .h264Realtime,
        fullRange: Bool = false
    ) throws {
        guard (64...1920).contains(width), (64...1080).contains(height), width % 2 == 0, height % 2 == 0,
            [30, 60].contains(fps), Self.ladder.contains(mbps)
        else { throw Fault.bounds }
        self.width = width
        self.height = height
        self.fps = fps
        self.mbps = mbps
        self.preset = preset
        self.fullRange = fullRange
    }
}

public final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    public init(_ value: Value) { self.value = value }
    @discardableResult
    public func withLock<T>(_ work: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try work(&value)
    }
    public var snapshot: Value { withLock { $0 } }
}

/// Exactly one item being processed and at most one newer waiting item.
/// Replaced items are released outside the lock. Never use this for interdependent access units.
public final class LatestWorker<T>: @unchecked Sendable {
    private struct State {
        var running = false, closed = false
        var pending: T?
        var replaced = 0, peak = 0
    }
    private let state = Locked(State())
    private let queue: DispatchQueue
    private let handle: (T) -> Void
    public init(label: String, handle: @escaping (T) -> Void) {
        queue = DispatchQueue(label: label, qos: .userInteractive)
        self.handle = handle
    }
    @discardableResult public func put(_ next: T) -> Bool {
        var previous: T?
        let start = state.withLock { s -> Bool in
            guard !s.closed else { return false }
            previous = s.pending
            if previous != nil { s.replaced += 1 }
            s.pending = next
            s.peak = max(s.peak, s.running ? 2 : 1)
            if s.running { return false }
            s.running = true
            return true
        }
        withExtendedLifetime(previous) {}
        if start { queue.async { [weak self] in self?.drain() } }
        return previous != nil
    }
    private func drain() {
        while let next = state.withLock({ s -> T? in
            guard let item = s.pending else {
                s.running = false
                return nil
            }
            s.pending = nil
            return item
        }) { autoreleasepool { handle(next) } }
    }
    public func close() {
        state.withLock {
            $0.closed = true
            $0.pending = nil
        }
    }
    public var peak: Int { state.snapshot.peak }
    public var replaced: Int { state.snapshot.replaced }
    /// Test and report finalization, from outside the worker queue.
    public func drained() { queue.sync {} }
}

public enum Mono {
    public static var ns: UInt64 { DispatchTime.now().uptimeNanoseconds }
    public static func ns(seconds: Double) -> UInt64 {
        guard seconds.isFinite, seconds > 0, seconds < 1.8e10 else { return 0 }
        return UInt64(seconds * 1e9)
    }
    public static func ns(ticks: UInt64) -> UInt64 {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return UInt64(Double(ticks) * Double(info.numer) / Double(info.denom))
    }
}

public enum Stage: String, Codable, CaseIterable {
    case i1 = "I1"
    case i2 = "I2"
    case i3 = "I3"
    case i4 = "I4"
    case f1 = "F1"
    case f2 = "F2"
    case f3 = "F3"
    case f4 = "F4"
    case f5 = "F5"
    case f6 = "F6"
    case f7 = "F7"
    case f8 = "F8"
    case f9 = "F9"
    case f10 = "F10"
    case f11 = "F11"
    case linkClass, rttUS, minRTTUS, srttUS, jitterUS, queueDelayUS, targetKbps, highRTT, freshnessDrop, freshnessTotal
    case wanBudget, codedAttemptBytes, encoderSkipped, refinementDeferred, refinementSkipped, recoveryRequested
    case videoActive, videoIdle, videoBytes, videoEnd, refined, textSent, textReceived
    case audioCapture, audioEncode, audioReceive, audioDecode, audioDepth, audioDrop, audioUnavailable
    case gpuDone, drawableWait, gpuBusy, displayFallback, displayInterval, drawableRetry, visible, hidden
    case source, captured, idle, duplicate, encoded, decoded, presented, dropped, queue, bitrate, thermal, failure,
        refresh, probe
}
public struct Sample: Codable {
    public let stage: Stage, ns: UInt64
    public let frame: UInt64?, event: UInt64?, count: Int?
    public init(stage: Stage, ns: UInt64, frame: UInt64? = nil, event: UInt64? = nil, count: Int? = nil) {
        self.stage = stage
        self.ns = ns
        self.frame = frame
        self.event = event
        self.count = count
    }
}

/// Closed fields. Never accept an arbitrary string, content, filename or error description.
public final class Trace: @unchecked Sendable {
    public let origin = Mono.ns
    public let metrics: SessionMetrics?
    public let features: FeatureMeter
    private let output: FileHandle?
    private struct State {
        var counts = [Stage: Int](), failed = false
        var samples = [Sample]()
        var lastDecode: UInt64?, lastPresentation: UInt64?, lastPresentedEvent: UInt64?
    }
    private let state = Locked(State())
    private let encoder = JSONEncoder()
    private let writer = DispatchQueue(label: "nearview.trace", qos: .utility)
    private let slots = DispatchSemaphore(value: 2048)
    private let writeFailed = Locked(false)
    private let limit: Int
    public init(file: URL? = nil, retain: Int = 0, metrics: SessionMetrics? = nil) throws {
        self.metrics = metrics
        features = metrics?.features ?? FeatureMeter()
        limit = min(250_000, max(0, retain))
        if let file {
            try Data().write(to: file, options: .atomic)
            output = try FileHandle(forWritingTo: file)
        } else {
            output = nil
        }
    }
    public func mark(
        _ stage: Stage, _ frame: UInt64? = nil, event: UInt64? = nil, count: Int? = nil, at time: UInt64 = Mono.ns
    ) {
        features.observe(stage, count: count, time: time)
        metrics?.observe(stage, frame: frame, count: count, time: time)
        let sample = Sample(
            stage: stage, ns: time >= origin ? time - origin : 0, frame: frame, event: event, count: count)
        state.withLock { s in
            s.counts[stage, default: 0] += 1
            if stage == .f9 { s.lastDecode = max(sample.ns, s.lastDecode ?? 0) }
            if stage == .f11 {
                s.lastPresentation = max(sample.ns, s.lastPresentation ?? 0)
                if let event { s.lastPresentedEvent = max(event, s.lastPresentedEvent ?? 0) }
            }
            if s.samples.count < limit { s.samples.append(sample) }
            if let output, !s.failed {
                guard slots.wait(timeout: .now()) == .success else {
                    s.failed = true
                    return
                }
                writer.async { [encoder, slots, writeFailed] in
                    defer { slots.signal() }
                    guard !writeFailed.snapshot else { return }
                    do {
                        var line = try encoder.encode(sample)
                        line.append(10)
                        try output.write(contentsOf: line)
                    } catch { writeFailed.withLock { $0 = true } }
                }
            }
        }
    }
    public var recordsSamples: Bool { output != nil || limit > 0 }
    public var lastPresentedEvent: UInt64? { state.withLock { $0.lastPresentedEvent } }
    public var tailAfterPresentationNS: UInt64? {
        state.withLock { s in
            guard let latest = s.lastDecode, let shown = s.lastPresentation else { return nil }
            return latest > shown ? latest - shown : 0
        }
    }
    public var failed: Bool { state.withLock { $0.failed } || writeFailed.snapshot }
    public func total(_ stage: Stage) -> Int { state.withLock { $0.counts[stage] ?? 0 } }
    public var samples: [Sample] { state.withLock { $0.samples } }
    public func flush() throws {
        try writer.sync { try output?.synchronize() }
        if failed { throw Fault.state }
    }
    deinit { writer.sync { try? output?.close() } }
}

extension Trace {
    public static func session(record: Bool, role: String) throws -> Trace {
        guard ["host", "mac", "phone"].contains(role) else { throw Fault.bounds }
        let metrics = role == "phone" ? nil : SessionMetrics()
        guard record else { return try Trace(metrics: metrics) }
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("Nearview/Traces", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return try Trace(file: dir.appendingPathComponent("\(role)-\(nonce()).jsonl"), metrics: metrics)
    }
}
