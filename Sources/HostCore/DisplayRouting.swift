#if os(macOS)
import AppKit
import Foundation
import MediaCore
import ScreenCaptureKit
import SharedProtocol
import VideoToolbox

/// This surface only exists for display shares explicitly extended by
/// the owner. Implementations serialize updates on the publisher's task.
protocol LiveDisplaySource: FrameSource {
    var canSwitchDisplays: Bool { get }
    var currentDisplay: UInt32? { get }
    var needsDisplayRepair: Bool { get }
    var onDisplayLoss: (() -> Void)? { get set }
    func inventory(preferred: UInt32?) async throws -> DisplayInventory
    func activate(_ display: DisplayInfo, spec: VideoSpec) async throws
    func resumeVideo()
}

struct DisplayDescriptor: Equatable {
    let id: UInt32
    let bounds: CGRect
    let scale: Double
    let builtIn: Bool
    func info(primary: UInt32, active: UInt32) throws -> DisplayInfo {
        guard !bounds.isEmpty, scale.isFinite, (0.25...8).contains(scale),
            (1...16384).contains(bounds.width), (1...16384).contains(bounds.height) else { throw Fault.bounds }
        return try DisplayInfo(
            id: id, pixelWidth: Int((bounds.width * scale).rounded()), pixelHeight: Int((bounds.height * scale).rounded()),
            logicalWidth: Int(bounds.width), logicalHeight: Int(bounds.height), scaleFactor: scale,
            isPrimary: id == primary, isActive: id == active, isBuiltIn: builtIn)
    }
    static func inventory(_ list: [Self], primary: UInt32, current: UInt32?, preferred: UInt32?) throws
        -> DisplayInventory
    {
        guard list.contains(where: { $0.id == primary }) else { throw Fault.stale }
        let active = [preferred, current].compactMap { $0 }.first { id in list.contains { $0.id == id } } ?? primary
        let ordered = list.sorted {
            if ($0.id == primary) != ($1.id == primary) { return $0.id == primary }
            return ($0.bounds.minX, $0.bounds.minY, $0.id) < ($1.bounds.minX, $1.bounds.minY, $1.id)
        }
        return try DisplayInventory(displays: ordered.map { try $0.info(primary: primary, active: active) })
    }
}

/// Keep the live stream (and its audio output) intact while switching.
protocol DisplayStreamUpdates: AnyObject {
    associatedtype Filter
    func updateContentFilter(_ filter: Filter) async throws
    func updateConfiguration(_ config: SCStreamConfiguration) async throws
}
extension SCStream: DisplayStreamUpdates {
    typealias Filter = SCContentFilter
}

extension DisplayInfo {
    func install<S: DisplayStreamUpdates>(on stream: S?, filter: S.Filter, config: SCStreamConfiguration) async throws {
        config.width = pixelWidth
        config.height = pixelHeight
        guard let stream else { return }
        try await stream.updateContentFilter(filter)
        try Task.checkCancellation()
        try await stream.updateConfiguration(config)
    }

    /// ScreenCaptureKit uses the exact backing pixels. The coded picture
    /// remains within the existing hardware decoder and WAN frame limits.
    func video(like base: VideoSpec) throws -> VideoSpec {
        let ratio = min(1, 1920 / Double(pixelWidth), 1080 / Double(pixelHeight))
        return try VideoSpec(width: Int(Double(pixelWidth) * ratio / 2) * 2,
                             height: Int(Double(pixelHeight) * ratio / 2) * 2,
                             fps: base.fps, mbps: base.mbps, preset: base.preset, fullRange: base.fullRange)
    }
}

/// Never CPU-map the full display. Reuse bounded IOSurfaces for the
/// VideoToolbox downscale when the backing size exceeds the coded size.
final class DisplayScaler {
    private let pool: CVPixelBufferPool
    private let transfer: VTPixelTransferSession
    private let spec: VideoSpec
    init(_ spec: VideoSpec, format: OSType) throws {
        var session: VTPixelTransferSession?
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: spec.width, kCVPixelBufferHeightKey: spec.height,
            kCVPixelBufferPixelFormatTypeKey: format, kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
        ]
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
            let session, CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool) == kCVReturnSuccess,
            let pool else { throw Fault.hardware }
        transfer = session
        self.pool = pool
        self.spec = spec
    }
    func convert(_ image: CVPixelBuffer) throws -> CVPixelBuffer? {
        var output: CVPixelBuffer?
        let options = [kCVPixelBufferPoolAllocationThresholdKey: 5] as CFDictionary
        let result = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, options, &output)
        if result == kCVReturnWouldExceedAllocationThreshold { return nil }
        guard result == kCVReturnSuccess, let output,
            VTPixelTransferSessionTransferImage(transfer, from: image, to: output) == noErr else { throw Fault.hardware }
        spec.tag(output)
        return output
    }
    deinit { VTPixelTransferSessionInvalidate(transfer) }
}

final class DisplayMonitor {
    let observer: NSObjectProtocol
    init(changed: @escaping () -> Void) {
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil
        ) { _ in changed() }
    }
    deinit { NotificationCenter.default.removeObserver(observer) }
}
#endif
