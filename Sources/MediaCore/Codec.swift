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

public struct EncoderTuning: Sendable, Equatable {
    public var zeroDelay: Bool
    public var prioritizeSpeed: Bool
    public var limitNetworkBursts = false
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
    public let windowBytes: Int?
    public let completedForTimeout: Int
}

/// Called on a serial worker. One in-flight sample bounds references retained by the app.
public final class VideoEncoder {
    public let spec: VideoSpec
    private let session: VTCompressionSession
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
        return EncoderReadback(
            hardwareProperty: sessionHardware, hardware: hardware,
            realTime: flag(session, kVTCompressionPropertyKey_RealTime),
            reordering: flag(session, kVTCompressionPropertyKey_AllowFrameReordering),
            prioritizeSpeed: flag(session, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality),
            lowLatencyRequested: spec.preset.lowLatency, delaySetStatus: delayStatus, speedSetStatus: speedStatus,
            maxDelay: result == noErr ? (delay as? NSNumber)?.intValue : nil, windowBytes: windowBytes,
            completedForTimeout: completions)
    }
    public init(_ spec: VideoSpec, hardwareRequired: Bool = true, tuning: EncoderTuning = .standard) throws {
        self.spec = spec
        var options: [CFString: Any] = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true]
        if hardwareRequired { options[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true }
        if spec.preset.lowLatency { options[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        var instance: VTCompressionSession?
        try check(
            VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault, width: Int32(spec.width), height: Int32(spec.height),
                codecType: spec.preset.hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
                encoderSpecification: options as CFDictionary, imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: nil, refcon: nil, compressionSessionOut: &instance))
        guard let instance else { throw Fault.hardware }
        session = instance
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: spec.fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: spec.fps * 2,
            kVTCompressionPropertyKey_AverageBitRate: spec.mbps * 1_000_000,
            kVTCompressionPropertyKey_ProfileLevel: spec.preset.hevc
                ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_4_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
        ]
        for (key, value) in props {
            try check(VTSessionSetProperty(session, key: key, value: value as CFTypeRef))
        }
        // Optional performance hints have device-specific support. Preserve the
        // working real-time configuration and report the status of each attempt.
        if tuning.zeroDelay {
            delayStatus = VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_MaxFrameDelayCount,
                value: NSNumber(value: 0))
        }
        if tuning.prioritizeSpeed {
            speedStatus = VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
                value: kCFBooleanTrue)
        }
        if tuning.limitNetworkBursts, !spec.preset.lowLatency {
            // A 1080p keyframe alone could fill the LAN's three-frame ACK
            // window. Request a short peak limit alongside the adaptive average.
            // Keep at least 375 kB of room even on the lower bitrate rungs.
            let limits = [NSNumber(value: max(375_000, spec.mbps * 25_000)), NSNumber(value: 0.1)]
            rateLimitSet =
                VTSessionSetProperty(
                    session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray) == noErr
        }
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
    }
    deinit { VTCompressionSessionInvalidate(session) }
    public func setBitrate(_ mbps: Int) throws {
        guard (1...30).contains(mbps) else { throw Fault.bounds }
        try applyRate(mbps)
    }
    /// Spend extra bits on the residual of the stationary picture. Throwing
    /// away the reference with a forced IDR can blur already sharp text.
    /// The network burst cap, GOP and active-motion rate stay in force.
    public func refine(_ frame: RawFrame, activeRate: Int) throws -> AccessUnit {
        guard (1...30).contains(activeRate) else { throw Fault.bounds }
        try applyRate(min(60, activeRate * 4))
        let unit: AccessUnit
        do { unit = try encode(frame) } catch {
            try? applyRate(activeRate)
            throw error
        }
        try applyRate(activeRate)
        return unit
    }
    private func applyRate(_ mbps: Int) throws {
        try check(
            VTSessionSetProperty(
                session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: mbps * 1_000_000)))
    }
    public func encode(_ frame: RawFrame, forceIDR: Bool = false) throws -> AccessUnit {
        guard frame.id > 0, frame.id < UInt64(Int64.max), spec.matches(frame.pixel, allowBGRA: true) else {
            throw Fault.format
        }
        let pts = CMTime(value: Int64(frame.id), timescale: Int32(spec.fps))
        let properties: CFDictionary? = forceIDR ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let done = DispatchSemaphore(value: 0)
        let output = Locked<(OSStatus, CMSampleBuffer?)>((-1, nil))
        try check(
            VTCompressionSessionEncodeFrame(
                session, imageBuffer: frame.pixel, presentationTimeStamp: pts,
                duration: CMTime(value: 1, timescale: Int32(spec.fps)), frameProperties: properties, infoFlagsOut: nil
            ) { status, _, sample in
                output.withLock { $0 = (status, sample) }
                done.signal()
            })
        if done.wait(timeout: .now() + 0.012) != .success {
            completions += 1
            try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: pts))
            guard done.wait(timeout: .now() + 2) == .success else { throw Fault.timeout }
        }
        let (status, result) = output.snapshot
        try check(status)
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
    private let session: VTDecompressionSession
    private let format: CMVideoFormatDescription
    public let config: VideoConfig
    private var last: UInt64 = 0
    public private(set) var needsSync = true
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
            VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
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
