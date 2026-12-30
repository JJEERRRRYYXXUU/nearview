import Foundation
import SharedProtocol
import VideoToolbox

private func flag(_ session: VTSession, _ key: CFString) -> Bool? {
    var value: CFTypeRef?
    let status = withUnsafeMutablePointer(to: &value) {
        VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: $0)
    }
    guard status == noErr else { return nil }
    return value as? Bool
}

public enum EncodeDisposition: Error { case skipped }

public struct EncoderTuning: Sendable, Equatable {
    public var zeroDelay: Bool
    public var prioritizeSpeed: Bool
    public var limitNetworkBursts = false
    /// Motion may use the low-latency encoder without a hardware peak
    /// window. The publisher still enforces its byte limit before sending.
    public var motion = false
    public var wanBudget: WANBudget?
    public init(zeroDelay: Bool = false, prioritizeSpeed: Bool = false) {
        self.zeroDelay = zeroDelay
        self.prioritizeSpeed = prioritizeSpeed
    }
    public static let standard = EncoderTuning()
}

/// Only fixed numeric or Boolean fields read from the running compression
/// session. Absence of a property is distinct from a false readback.
public struct EncoderReadback: Codable {
    public let hardwareProperty, hardware, realTime, reordering, prioritizeSpeed: Bool?
    public let lowLatencyRequested: Bool
    public let delaySetStatus, speedSetStatus: OSStatus?
    public let maxDelay: Int?
    public let windowBytes, averageBitRate, keyFrameInterval: Int?
    public let profileMatches: Bool
    public let quality: Double?
    public let completedForTimeout: Int
}

/// Called on a serial worker. One in-flight sample bounds references retained by the app.
public final class VideoEncoder {
    public let spec: VideoSpec
    private let session: VTCompressionSession
    public let attemptedLowLatency = true
    public let usesLowLatencyRateControl: Bool
    public private(set) var config: VideoConfig?
    public var sessionHardware: Bool? { flag(session, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder) }
    public var hardware: Bool? {
        if let direct = sessionHardware { return direct }
        var value: CFTypeRef?
        var list: CFArray?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_EncoderID, allocator: nil, valueOut: $0)
        }
        guard status == noErr, let id = value as? String, VTCopyVideoEncoderList(nil, &list) == noErr,
            let entries = list as? [[CFString: Any]]
        else { return nil }
        let row = entries.first { ($0[kVTVideoEncoderList_EncoderID] as? String) == id }
        return row?[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool
    }
    private var delayStatus: OSStatus?, speedStatus: OSStatus?
    private var completions = 0
    private var rateLimitSet = false
    private var lastTick: Int64 = 0
    private var wanBudget: WANBudget?
    private let limitNetworkBursts: Bool
    /// Return the actual VideoToolbox readback for the 100 ms window.
    private var windowBytes: Int? {
        guard rateLimitSet else { return nil }
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, allocator: nil, valueOut: $0)
        }
        guard status == noErr, let limits = value as? [NSNumber], limits.count == 2,
            abs(limits[1].doubleValue - 0.1) < 0.000001
        else { return nil }
        return limits[0].intValue
    }
    /// Read after draining the serial encoder. No property lookup per frame.
    public var readback: EncoderReadback {
        var delay: CFTypeRef?
        let result = withUnsafeMutablePointer(to: &delay) {
            VTSessionCopyProperty(
                session, key: kVTCompressionPropertyKey_MaxFrameDelayCount,
                allocator: nil, valueOut: $0)
        }
        func read(_ key: CFString) -> CFTypeRef? {
            var value: CFTypeRef?
            let status = withUnsafeMutablePointer(to: &value) {
                VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: $0)
            }
            guard status == noErr else { return nil }
            return value
        }
        let profile = read(kVTCompressionPropertyKey_ProfileLevel) as? String
        let prefix = spec.preset.hevc ? "HEVC_Main_" : "H264_High_"
        return EncoderReadback(
            hardwareProperty: sessionHardware, hardware: hardware,
            realTime: flag(session, kVTCompressionPropertyKey_RealTime),
            reordering: flag(session, kVTCompressionPropertyKey_AllowFrameReordering),
            prioritizeSpeed: flag(session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality),
            lowLatencyRequested: usesLowLatencyRateControl, delaySetStatus: delayStatus, speedSetStatus: speedStatus,
            maxDelay: result == noErr ? (delay as? NSNumber)?.intValue : nil, windowBytes: windowBytes,
            averageBitRate: (read(kVTCompressionPropertyKey_AverageBitRate) as? NSNumber)?.intValue,
            keyFrameInterval: (read(kVTCompressionPropertyKey_MaxKeyFrameInterval) as? NSNumber)?.intValue,
            profileMatches: profile?.hasPrefix(prefix) == true,
            quality: (read(kVTCompressionPropertyKey_Quality) as? NSNumber)?.doubleValue,
            completedForTimeout: completions)
    }
    public init(_ spec: VideoSpec, hardwareRequired: Bool = true, tuning: EncoderTuning = .standard) throws {
        self.spec = spec
        limitNetworkBursts = tuning.limitNetworkBursts
        var options: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        if hardwareRequired { options[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true }
        func create(_ lowLatency: Bool) throws -> VTCompressionSession {
            var settings = options
            if lowLatency { settings[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
            var instance: VTCompressionSession?
            try check(VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(spec.width), height: Int32(spec.height),
                codecType: spec.preset.hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: settings as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &instance))
            guard let instance else { throw Fault.hardware }
            return instance
        }
        // Ask for LLRC on every hardware path. Some encoders decline both
        // MaxFrameDelayCount and DataRateLimits. Never trade a bounded native
        // still pass for an unbounded IDR. Explicit motion uses synchronous
        // one-picture submission and the publisher's additional byte gate.
        let low = try? create(true)
        let delay = low.map { VTSessionSetProperty($0, key: kVTCompressionPropertyKey_MaxFrameDelayCount,
                                                   value: NSNumber(value: 0)) }
        var bounded = delay == noErr
        if let low, let budget = tuning.wanBudget, !tuning.motion {
            let limits = [NSNumber(value: budget.windowBytes), NSNumber(value: 0.1)] as CFArray
            bounded = bounded && VTSessionSetProperty(low, key: kVTCompressionPropertyKey_DataRateLimits, value: limits) == noErr
        }
        if let low, bounded || tuning.motion || (spec.preset.lowLatency && tuning.wanBudget == nil) {
            session = low
            usesLowLatencyRateControl = true
            delayStatus = delay
        } else {
            if let low { VTCompressionSessionInvalidate(low) }
            session = try create(false)
            usesLowLatencyRateControl = false
        }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: spec.fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: spec.fps * (tuning.wanBudget == nil ? 2 : 6),
            kVTCompressionPropertyKey_AverageBitRate: (tuning.wanBudget?.kbps ?? spec.mbps * 1000) * 1000,
            kVTCompressionPropertyKey_ProfileLevel: spec.preset.hevc
                ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
        ]
        for (key, value) in props {
            try check(VTSessionSetProperty(session, key: key, value: value as CFTypeRef))
        }
        if !usesLowLatencyRateControl {
            // Some hardware exposes a read-only zero when reordering is off.
            // Verify the resulting limit after Prepare rather than treating
            // a declined write as a positive or negative readback.
            delayStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount,
                                               value: NSNumber(value: 0))
        }
        guard flag(session, kVTCompressionPropertyKey_RealTime) == true,
              flag(session, kVTCompressionPropertyKey_AllowFrameReordering) == false else { throw Fault.hardware }
        // A device may decline the optional speed hint.
        if tuning.prioritizeSpeed {
            speedStatus = VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue)
        }
        if let budget = tuning.wanBudget {
            wanBudget = budget
            setWindow(budget.windowBytes)
        } else if tuning.limitNetworkBursts, !spec.preset.lowLatency {
            // A 1080p keyframe alone could fill the LAN's two-frame ACK
            // window. Request a short peak limit alongside the adaptive average.
            // Keep at least 375 kB of room even on the lower bitrate rungs.
            setWindow(max(375_000, spec.mbps * 25_000))
        }
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
        guard readback.maxDelay.map({ $0 == 0 }) ?? usesLowLatencyRateControl else { throw Fault.hardware }
    }
    deinit { VTCompressionSessionInvalidate(session) }
    private func setWindow(_ bytes: Int?) {
        // Some low-latency hardware presets decline a peak-rate hint.
        // The publisher also enforces a byte budget on the actual output.
        let limits: [NSNumber] = bytes.map { [NSNumber(value: $0), NSNumber(value: 0.1)] } ?? []
        let result = VTSessionSetProperty(
            session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
        rateLimitSet = result == noErr && bytes != nil
    }
    /// Called only on the serial encoder queue, including when an apparent
    /// LAN connection is reclassified after its first RTT observations.
    public func setTarget(kbps: Int, wan: Bool) throws {
        guard (1000...30_000).contains(kbps) else { throw Fault.bounds }
        let budget = wan ? WANBudget(kbps: kbps) : nil
        guard budget == nil || budget?.kbps == kbps else { throw Fault.bounds }
        if (wanBudget != nil) != wan {
            try check(
                VTSessionSetProperty(
                    session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                    value: NSNumber(value: spec.fps * (wan ? 6 : 2))))
        }
        let expanding = kbps > (wanBudget?.kbps ?? spec.mbps * 1000)
        let changed = wanBudget != budget
        let cap =
            budget?.windowBytes
            ?? (limitNetworkBursts && !spec.preset.lowLatency ? max(375_000, spec.mbps * 25_000) : nil)
        if changed && expanding { setWindow(cap) }
        try applyKbps(kbps)
        if changed && !expanding { setWindow(cap) }
        wanBudget = budget
    }
    public func setBitrate(_ mbps: Int) throws {
        guard (1...30).contains(mbps) else { throw Fault.bounds }
        try setTarget(kbps: mbps * 1000, wan: false)
    }
    // A session-wide Quality or base QP would bypass normal rate control.
    // Bound only this attempt, then restore the active motion settings.
    public func retrySync(_ frame: RawFrame, minimumQP: Int) throws -> AccessUnit {
        guard let budget = wanBudget, (1...51).contains(minimumQP) else { throw Fault.state }
        let ratio = minimumQP < 40 ? 60 : (minimumQP < 46 ? 30 : 10)
        setWindow(budget.pictureBytes * ratio / 100)
        let key = kVTCompressionPropertyKey_MinAllowedFrameQP
        let bounded = VTSessionSetProperty(session, key: key, value: NSNumber(value: minimumQP)) == noErr
        defer {
            if bounded { VTSessionSetProperty(session, key: key, value: NSNumber(value: 0)) }
            setWindow(budget.windowBytes)
        }
        let unit = try withRate(max(200, budget.kbps * ratio / 100), restore: budget.kbps) {
            try encode(frame, forceIDR: true)
        }
        return unit
    }
    public func refine(_ frame: RawFrame, activeRate: Int) throws -> AccessUnit {
        guard (1...30).contains(activeRate) else { throw Fault.bounds }
        let original = wanBudget?.kbps ?? activeRate * 1000
        let peak = min(60_000, original * (original < 2500 ? 1 : 6))
        let key = kVTCompressionPropertyKey_MaxAllowedFrameQP
        let highDetail = original >= 6000 && VTSessionSetProperty(
            session, key: key, value: NSNumber(value: 28)) == noErr
        defer {
            if highDetail { VTSessionSetProperty(session, key: key, value: NSNumber(value: 51)) }
        }
        return try withRate(peak, restore: original) { try encode(frame) }
    }
    private func withRate(_ rate: Int, restore: Int, action: () throws -> AccessUnit) throws -> AccessUnit {
        try applyKbps(rate)
        let result = Result(catching: action)
        try applyKbps(restore)
        return try result.get()
    }
    private func applyKbps(_ kbps: Int) throws {
        try check(
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: kbps * 1000)))
    }
    public func encode(_ frame: RawFrame, forceIDR: Bool = false) throws -> AccessUnit {
        guard frame.id > 0, frame.id < UInt64(Int64.max), spec.matches(frame.pixel, allowBGRA: true) else {
            throw Fault.format
        }
        // A bounded keyframe retry keeps the same source ID but must use a
        // later codec timestamp. No discarded attempt reaches the wire.
        guard lastTick < Int64.max else { throw Fault.bounds }
        // A skipped capture is not extra bitrate credit for the next access unit.
        lastTick = wanBudget != nil ? lastTick + 1 : max(lastTick + 1, Int64(frame.id))
        let pts = CMTime(value: lastTick, timescale: Int32(spec.fps))
        let properties: CFDictionary? = forceIDR ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let done = DispatchSemaphore(value: 0)
        let output = Locked<(OSStatus, VTEncodeInfoFlags, CMSampleBuffer?)>((-1, [], nil))
        try check(
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: frame.pixel, presentationTimeStamp: pts,
                duration: CMTime(value: 1, timescale: Int32(spec.fps)), frameProperties: properties, infoFlagsOut: nil
            ) { status, flags, sample in
                output.withLock { $0 = (status, flags, sample) }
                done.signal()
            })
        // A session that does not expose a delay limit must not hold a
        // reference for a future input. Drain this timestamp immediately.
        if usesLowLatencyRateControl && delayStatus != noErr {
            try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts))
        }
        if done.wait(timeout: .now() + 0.012) != .success {
            completions += 1
            try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts))
            guard done.wait(timeout: .now() + 2) == .success else { throw Fault.timeout }
        }
        let (status, flags, result) = output.snapshot
        try check(status)
        if flags.contains(.frameDropped) { throw EncodeDisposition.skipped }
        guard let sample = result, sample.presentationTimeStamp == pts, let block = sample.dataBuffer,
            let format = sample.formatDescription
        else { throw Fault.format }
        let sync = (sample.sampleAttachments.first?[.notSync] as? Bool) != true
        if config == nil || sync { config = try VideoConfig(spec: spec, format: format) }
        let size = CMBlockBufferGetDataLength(block)
        guard (1...AccessUnit.maxSize).contains(size) else { throw Fault.bounds }
        var bytes = Data(count: size)
        try bytes.withUnsafeMutableBytes { ptr in
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: ptr.baseAddress!))
        }
        return try AccessUnit(id: frame.id, sync: sync, bytes: bytes, hevc: spec.preset.hevc)
    }
}

public final class VideoDecoder {
    public static var supportsHEVC: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #endif
    }
    private let session: VTDecompressionSession
    private let format: CMVideoFormatDescription
    public let config: VideoConfig
    private var last: UInt64 = 0
    public private(set) var needsSync = true
    /// No asynchronous or temporal processing flags. One synchronous output
    /// must have the submitted PTS before the next access unit is accepted.
    public static let decodeFlags: VTDecodeFrameFlags = []
    public var hardware: Bool? { flag(session, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder) }
    public init(_ config: VideoConfig, hardwareRequired: Bool = true) throws {
        // Keep the device invariant here as well as at the receiver call site.
        #if os(iOS) && !targetEnvironment(simulator)
        guard hardwareRequired else { throw Fault.hardware }
        #endif
        self.config = config
        format = try config.makeFormat()
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: config.spec.pixelType, kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        var options = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        if hardwareRequired { options[kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] = true }
        var instance: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: options as CFDictionary,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &instance)
        // Decoder availability is a local capability, not a malformed peer packet.
        if status == kVTCouldNotFindVideoDecoderErr || status == kVTVideoDecoderNotAvailableNowErr {
            throw Fault.hardware
        }
        try check(status)
        guard let instance else { throw Fault.hardware }
        session = instance
        try check(VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue))
    }
    deinit { VTDecompressionSessionInvalidate(session) }
    public func invalidateReferences() { needsSync = true }
    public func decode(_ unit: AccessUnit) throws -> RawFrame {
        guard unit.id > last else { throw Fault.stale }
        guard !needsSync || unit.sync else { throw Fault.missing }
        needsSync = true
        let sample = try unit.sample(format: format, fps: config.spec.fps)
        let output = Locked<(OSStatus, CVPixelBuffer?, CMTime)>((-1, nil, .invalid))
        let done = DispatchSemaphore(value: 0)
        try check(
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: Self.decodeFlags, infoFlagsOut: nil) {
                code, _, buffer, pts, _ in
                output.withLock { $0 = (code, buffer, pts) }
                done.signal()
            })
        guard done.wait(timeout: .now() + 2) == .success else { throw Fault.timeout }
        let (code, pixel, pts) = output.snapshot
        try check(code)
        guard let pixel, config.spec.matches(pixel), pts == sample.presentationTimeStamp else { throw Fault.format }
        last = unit.id
        needsSync = false
        return RawFrame(id: unit.id, pixel: pixel)
    }
}
