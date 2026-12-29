#if os(macOS)
import ScreenCaptureKit
import CoreGraphics
import CoreMedia
import Foundation
import SharedProtocol
import MediaCore

public enum CaptureSelection {
    case display(SCDisplay)
    case window(SCWindow)
    public var displayID: CGDirectDisplayID? {
        if case .display(let display) = self { return display.displayID }
        return nil
    }
    public var size: CGSize {
        switch self {
        case .display(let d): return CGDisplayBounds(d.displayID).size
        case .window(let w): return w.frame.size
        }
    }
    public var filter: SCContentFilter {
        switch self {
        case .display(let display): return SCContentFilter(display: display, excludingWindows: [])
        case .window(let window): return SCContentFilter(desktopIndependentWindow: window)
        }
    }
    public func video(preset: MediaPreset, mbps: Int, fullRange: Bool) throws -> VideoSpec {
        guard size.width > 0, size.height > 0 else { throw Fault.bounds }
        let scale = min(1920 / size.width, 1080 / size.height)
        return try VideoSpec(
            width: Int(size.width * scale / 2) * 2, height: Int(size.height * scale / 2) * 2,
            mbps: mbps, preset: preset, fullRange: fullRange)
    }
}

/// No discovery, recording, microphone, or permission requests during initialization.
/// The host must present a source selection before constructing a live capture.
public final class ScreenCaptureKitSource: NSObject, AudioFrameSource, SCStreamOutput, SCStreamDelegate {
    public let config: SCStreamConfiguration
    public let cursor = FrameCursor()
    private let trace: Trace
    private let selection: CaptureSelection, spec: VideoSpec, original: CGSize
    private let stream = Locked<SCStream?>(nil)
    private let work = DispatchQueue(label: "nearview.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "nearview.capture.audio", qos: .userInitiated)
    private let audioSink = Locked<((StereoBlock) -> Void)?>(nil)
    private var assembler = AudioCapture()
    public func setAudioSink(_ sink: ((StereoBlock) -> Void)?) { audioSink.withLock { $0 = sink } }
    private struct Callbacks {
        var deliver: ((RawFrame) -> Void)?
        var fail: ((Error) -> Void)?
        var last: UInt64 = 0
    }
    private let callbacks = Locked(Callbacks())
    public init(selection: CaptureSelection, spec: VideoSpec, depth: Int = 3, bgra: Bool = false, trace: Trace) throws {
        guard (3...5).contains(depth), !(bgra && spec.fullRange) else { throw Fault.bounds }
        self.selection = selection
        self.spec = spec
        self.trace = trace
        original = selection.size
        let config = SCStreamConfiguration()
        config.queueDepth = depth
        config.width = spec.width
        config.height = spec.height
        config.pixelFormat = bgra ? kCVPixelFormatType_32BGRA : spec.pixelType
        config.colorSpaceName = CGColorSpace.itur_709
        if !bgra { config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2 }
        config.minimumFrameInterval = CMTime(value: 1, timescale: Int32(spec.fps))
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.showsCursor = true
        config.capturesAudio = false
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        self.config = config
        super.init()
    }
    public func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        let includeAudio = audioSink.snapshot != nil
        do {
            try await begin(deliver: deliver, failure: failure, audio: includeAudio)
        } catch {
            guard includeAudio, audioSink.snapshot != nil else { throw error }
            trace.mark(.audioUnavailable)
            setAudioSink(nil)
            try await begin(deliver: deliver, failure: failure, audio: false)
        }
    }
    private func begin(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void, audio: Bool)
        async throws
    {
        config.capturesAudio = audio
        let local = SCStream(filter: selection.filter, configuration: config, delegate: self)
        if audio { try local.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try local.addStreamOutput(self, type: .screen, sampleHandlerQueue: work)
        try stream.withLock { ref in
            guard ref == nil else { throw Fault.state }
            callbacks.withLock { $0 = Callbacks(deliver: deliver, fail: failure) }
            ref = local
        }
        do {
            try await local.startCapture()
            if stream.snapshot !== local {
                try? await local.stopCapture()
                throw Fault.closed
            }
        } catch {
            await stop()
            throw error
        }
    }
    public func stop() async {
        let old = stream.withLock { ref -> SCStream? in
            defer {
                ref = nil
                callbacks.withLock { $0 = Callbacks() }
            }
            return ref
        }
        try? await old?.stopCapture()
        try? old?.removeStreamOutput(self, type: .screen)
        if config.capturesAudio { try? old?.removeStreamOutput(self, type: .audio) }
    }
    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        if self.stream.snapshot === stream { callbacks.snapshot.fail?(Fault.closed) }
    }
    public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard self.stream.snapshot === stream else { return }
        if type == .audio {
            guard let sink = audioSink.snapshot else { return }
            if !assembler.accept(buffer, trace: trace, deliver: sink) { setAudioSink(nil) }
            return
        }
        guard type == .screen else { return }
        let received = Mono.ns
        trace.mark(.source, at: received)
        guard buffer.isValid,
            let rows = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
            let row = rows.first, let raw = row[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else {
            trace.mark(.dropped)
            trace.metrics?.drop(.host)
            return
        }
        guard status == .complete else {
            if status == .stopped || status == .suspended || status == .blank { callbacks.snapshot.fail?(Fault.closed) }
            trace.mark(status == .idle ? .idle : .dropped)
            if status != .idle { trace.metrics?.drop(.host) }
            return
        }
        guard let image = buffer.imageBuffer, CVPixelBufferGetPixelFormatType(image) == config.pixelFormat,
            spec.matches(image, allowBGRA: true)
        else {
            callbacks.snapshot.fail?(Fault.format)
            return
        }
        if let id = selection.displayID, CGDisplayBounds(id).size != original {
            callbacks.snapshot.fail?(Fault.stale)
            return
        }
        if CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA { spec.tag(image) }
        let displayStamp = (row[.displayTime] as? UInt64).map(Mono.ns(ticks:)).flatMap {
            $0 > 0 && $0 <= received ? $0 : nil
        }
        let stamp = displayStamp ?? received
        let cb = callbacks.withLock { state -> Callbacks? in
            guard stamp > state.last else { return nil }
            state.last = stamp
            return state
        }
        guard let cb else {
            trace.mark(.duplicate)
            return
        }
        // Missing damage metadata is not evidence that a screen is unchanged.
        // Keep the capture interval intact so the very next dirty frame can wake us.
        let empty = (row[.dirtyRects] as? NSArray)?.count == 0
        guard let id = cursor.next(changed: !empty) else {
            trace.mark(.idle)
            return
        }
        if let displayStamp { trace.mark(.f1, id, at: displayStamp) } else { trace.mark(.failure, id, count: 6) }
        trace.mark(.f2, id, at: received)
        trace.mark(.captured, id)
        cb.deliver?(RawFrame(id: id, pixel: image, displayNS: stamp))
    }
}
#endif
