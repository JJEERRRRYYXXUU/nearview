#if os(macOS)
import CoreVideo
import MediaCore
import SharedProtocol
import VideoToolbox

/// A hardware encoder can overshoot its reported rate window on IDRs.
/// Retry only those pictures with progressively less spatial detail. Keep
/// geometry, range and the source event ID. A later P picture restores detail
/// against the actual transmitted reference. Never truncate a NAL unit.
public enum BoundedVideo {
    private static func resize(
        _ source: CVPixelBuffer, spec: VideoSpec, width: Int, height: Int,
        using transfer: VTPixelTransferSession
    ) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary]
        guard
            CVPixelBufferCreate(nil, width, height, spec.pixelType, attrs as CFDictionary, &result) == kCVReturnSuccess,
            let result
        else { throw Fault.capacity }
        spec.tag(result)
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: result) == noErr else {
            throw Fault.hardware
        }
        return result
    }

    /// A nil result means that the next submitted picture must be an IDR.
    public static func fit(
        _ unit: AccessUnit, frame: RawFrame, encoder: VideoEncoder, budget: WANBudget,
        refinement: Bool, trace: Trace? = nil
    ) throws -> AccessUnit? {
        trace?.mark(.codedAttemptBytes, count: unit.bytes.count)
        let limit = refinement ? budget.refinementBytes : budget.pictureBytes
        if unit.bytes.count <= limit { return unit }
        guard unit.sync && !refinement else { return nil }
        var transfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
            let transfer
        else { throw Fault.hardware }
        defer { VTPixelTransferSessionInvalidate(transfer) }
        let spec = encoder.spec
        for factor in [2, 4, 8, 16] {
            let low = try resize(
                frame.pixel, spec: spec, width: max(16, spec.width / (factor * 2) * 2),
                height: max(16, spec.height / (factor * 2) * 2), using: transfer)
            let full = try resize(low, spec: spec, width: spec.width, height: spec.height, using: transfer)
            let retry = RawFrame(id: frame.id, pixel: full, displayNS: frame.displayNS, eventID: frame.eventID)
            do {
                let next = try encoder.encode(retry, forceIDR: true)
                trace?.mark(.codedAttemptBytes, count: next.bytes.count)
                if next.sync && next.bytes.count <= limit { return next }
            } catch EncodeDisposition.skipped { continue }
        }
        return nil
    }
}
#endif
