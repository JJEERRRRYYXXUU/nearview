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
    public static func catalog(_ displays: [SCDisplay], current: UInt32? = nil, preferred: UInt32? = nil) throws
        -> DisplayInventory
    {
        let descriptors = displays.filter { CGDisplayIsActive($0.displayID) != 0 }.map { d in
            DisplayDescriptor(id: d.displayID, bounds: CGDisplayBounds(d.displayID),
                              scale: Double(Self.display(d).filter.pointPixelScale),
                              builtIn: CGDisplayIsBuiltin(d.displayID) != 0)
        }
        return try DisplayDescriptor.inventory(descriptors, primary: CGMainDisplayID(),
                                               current: current, preferred: preferred)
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
    public var backingSize: PixelSize {
        get throws {
            let scale = Double(filter.pointPixelScale)
            let points = size
            guard (0.25...8).contains(scale), (1...16384).contains(points.width),
                (1...16384).contains(points.height) else { throw Fault.bounds }
            return try PixelSize(Int((points.width * scale).rounded()), Int((points.height * scale).rounded()))
        }
    }
    public func video(preset: MediaPreset, mbps: Int, fullRange: Bool) throws -> VideoSpec {
        let base = try VideoSpec(mbps: mbps, preset: preset, fullRange: fullRange)
        return try backingSize.spec(like: base, quality: nil)
    }
}

/// No discovery, recording, microphone, or permission requests during initialization.
/// The host must present a source selection before constructing a live capture.
public final class ScreenCaptureKitSource: NSObject, AudioFrameSource, LiveDisplaySource, ResizableSource, SCStreamOutput, SCStreamDelegate {
    public let config: SCStreamConfiguration
    public let cursor = FrameCursor()
    private let trace: Trace
    private struct Plan {
        let selection: CaptureSelection
        let spec: VideoSpec
        let bounds: CGRect
        let scaler: DisplayScaler?
        let width, height: Int
        var paused = false, first = true, terminated = false
        var after: UInt64 = 0
    }
    private let plan: Locked<Plan>
    let canSwitchDisplays: Bool
    private var candidates = [UInt32: SCDisplay]()
    private let lossHandler = Locked<(() -> Void)?>(nil)
    var onDisplayLoss: (() -> Void)? {
        get { lossHandler.snapshot }
        set { lossHandler.withLock { $0 = newValue } }
    }
    var currentDisplay: UInt32? { plan.snapshot.selection.displayID }
    var needsDisplayRepair: Bool {
        let current = plan.snapshot
        guard let id = current.selection.displayID else { return false }
        return current.paused || current.terminated || CGDisplayBounds(id) != current.bounds
    }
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
    private let excluded: [SCRunningApplication]
    /// Exclude the owner UI from live pixels, including fresh pairing
    /// credentials. Apply the same filter to stills and display switches.
    private func sharedFilter(_ selection: CaptureSelection) -> SCContentFilter {
        if case .display(let display) = selection, !excluded.isEmpty {
            return SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
        }
        return selection.filter
    }
    public init(selection: CaptureSelection, spec: VideoSpec, depth: Int = 3, bgra: Bool = false, trace: Trace,
                allowDisplaySwitching: Bool = false, excluding: [SCRunningApplication] = []) throws {
        excluded = excluding
        guard depth == 3, !(bgra && spec.fullRange) else { throw Fault.bounds }
        self.trace = trace
        canSwitchDisplays = allowDisplaySwitching && selection.displayID != nil
        plan = Locked(Plan(selection: selection, spec: spec, bounds: selection.displayID.map { CGDisplayBounds($0) } ?? .zero,
                           scaler: nil, width: spec.width, height: spec.height))
        let config = SCStreamConfiguration()
        config.queueDepth = 3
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
    var backingSize: PixelSize { get throws { try plan.snapshot.selection.backingSize } }

    // runCapture serializes this with filter, resolution and stream changes.
    func setFPS(_ fps: Int) async throws {
        let interval = CMTime(value: 1, timescale: Int32(fps))
        guard config.minimumFrameInterval != interval else { return }
        let previous = config.minimumFrameInterval
        config.minimumFrameInterval = interval
        do {
            if let stream = stream.snapshot { try await stream.updateConfiguration(config) }
        } catch {
            config.minimumFrameInterval = previous
            throw error
        }
    }

    func resize(_ spec: VideoSpec) async throws {
        let size = try backingSize
        let scaler = try (size.width == spec.width && size.height == spec.height)
            ? nil : DisplayScaler(spec, format: config.pixelFormat)
        // Keep the selected window/display, capture at its actual backing size
        // and perform at most one transfer to the coded surface. No inventory.
        plan.withLock { $0.paused = true }
        work.sync {}
        config.width = size.width
        config.height = size.height
        if let stream = stream.snapshot { try await stream.updateConfiguration(config) }
        try Task.checkCancellation()
        plan.withLock { old in
            old = Plan(selection: old.selection, spec: spec, bounds: old.bounds, scaler: scaler,
                       width: size.width, height: size.height, paused: true, after: Mono.ns)
        }
    }
    func inventory(preferred: UInt32?) async throws -> DisplayInventory {
        guard canSwitchDisplays else { throw Fault.unauthorized }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let list = try CaptureSelection.catalog(content.displays, current: currentDisplay, preferred: preferred)
        candidates = Dictionary(content.displays.map { ($0.displayID, $0) }, uniquingKeysWith: { first, _ in first })
        return list
    }
    func activate(_ display: DisplayInfo, spec: VideoSpec) async throws {
        guard canSwitchDisplays, let chosen = candidates[display.id], CGDisplayIsActive(display.id) != 0
        else { throw Fault.stale }
        let next = CaptureSelection.display(chosen)
        let bounds = CGDisplayBounds(display.id)
        let scaler = try (display.pixelWidth == spec.width && display.pixelHeight == spec.height)
            ? nil : DisplayScaler(spec, format: config.pixelFormat)
        plan.withLock { $0.paused = true }
        // Flush an old screen callback without holding the audio queue.
        work.sync {}
        let local = stream.snapshot
        do {
            try await display.install(on: plan.snapshot.terminated ? nil : local, filter: sharedFilter(next), config: config)
        } catch {
            // A removed screen can terminate SCStream before macOS
            // delivers the display notification. Recover capture only.
            guard plan.snapshot.terminated || currentDisplay.map({ CGDisplayIsActive($0) == 0 }) == true
            else { throw error }
            plan.withLock { $0.terminated = true }
        }
        try Task.checkCancellation()
        guard CGDisplayIsActive(display.id) != 0, CGDisplayBounds(display.id) == bounds,
            bounds.width == CGFloat(display.logicalWidth), bounds.height == CGFloat(display.logicalHeight)
        else { throw Fault.stale }
        let restart = plan.withLock { old -> Bool in
            let restart = old.terminated
            old = Plan(selection: next, spec: spec, bounds: bounds, scaler: scaler,
                       width: display.pixelWidth, height: display.pixelHeight, paused: true, after: Mono.ns)
            return restart
        }
        if restart, let local {
            let cb = callbacks.snapshot
            guard let deliver = cb.deliver, let fail = cb.fail,
                stream.withLock({ ref in
                    guard ref === local else { return false }
                    ref = nil
                    return true
                }) else { throw Fault.closed }
            try? await local.stopCapture()
            try? local.removeStreamOutput(self, type: .screen)
            if config.capturesAudio { try? local.removeStreamOutput(self, type: .audio) }
            try Task.checkCancellation()
            do {
                try await begin(deliver: deliver, failure: fail, audio: config.capturesAudio)
            } catch {
                fail(error)
                throw error
            }
        }
    }

    func resumeVideo() {
        let generation = plan.withLock { current in
            current.paused = false
            return current.after
        }
        guard let local = stream.snapshot else { return }
        // A static screen may have supplied its only complete sample while
        // updates were fenced. Request at most one in-memory sample, using
        // the same owner-approved filter. A newer frame always wins.
        work.asyncAfter(deadline: .now() + .milliseconds(180)) { [weak self, weak local] in
            guard let self, let local, let current = self.pendingFrame(local, generation) else { return }
            let sample = SCStreamConfiguration()
            sample.width = current.width
            sample.height = current.height
            sample.pixelFormat = self.config.pixelFormat
            sample.colorSpaceName = self.config.colorSpaceName
            sample.colorMatrix = self.config.colorMatrix
            sample.preservesAspectRatio = true
            sample.scalesToFit = true
            sample.showsCursor = true
            sample.capturesAudio = false
            SCScreenshotManager.captureSampleBuffer(contentFilter: sharedFilter(current.selection), configuration: sample) {
                [weak self, weak local] buffer, _ in
                self?.work.async { [weak self, weak local] in
                    guard let self, let local, let pending = self.pendingFrame(local, generation),
                          let buffer, buffer.isValid, let image = buffer.imageBuffer else { return }
                    self.deliver(image, current: pending, stamp: nil, empty: false)
                }
            }
        }
    }

    private func pendingFrame(_ local: SCStream, _ generation: UInt64) -> Plan? {
        let current = plan.snapshot
        guard canSwitchDisplays, current.after == generation, current.first, !current.paused, !current.terminated,
            stream.snapshot === local, onDisplayLoss != nil, let id = current.selection.displayID,
            CGDisplayIsActive(id) != 0, CGDisplayBounds(id) == current.bounds,
            SessionGuard.onConsole, CGPreflightScreenCaptureAccess() else { return nil }
        return current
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
        let local = SCStream(filter: sharedFilter(plan.snapshot.selection), configuration: config, delegate: self)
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
        guard self.stream.snapshot === stream else { return }
        let detail = error as NSError
        let ownerStop = detail.domain == SCStreamError.errorDomain &&
            [SCStreamError.Code.userStopped, .userDeclined, .missingEntitlements].contains { $0.rawValue == detail.code }
        if !ownerStop, let loss = onDisplayLoss, let id = currentDisplay, CGDisplayIsActive(id) == 0,
            SessionGuard.onConsole, CGPreflightScreenCaptureAccess() {
            plan.withLock { $0.terminated = true; $0.paused = true }
            loss()
        } else {
            callbacks.snapshot.fail?(Fault.closed)
        }
    }
    public func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard self.stream.snapshot === stream else { return }
        if type == .audio {
            guard let sink = audioSink.snapshot else { return }
            if !assembler.accept(buffer, trace: trace, deliver: sink) { setAudioSink(nil) }
            return
        }
        guard type == .screen else { return }
        let current = plan.snapshot
        guard !current.paused else { return }
        if let id = current.selection.displayID, CGDisplayIsActive(id) == 0 || CGDisplayBounds(id) != current.bounds {
            if let loss = onDisplayLoss {
                plan.withLock { $0.paused = true }
                loss()
            } else { callbacks.snapshot.fail?(Fault.stale) }
            return
        }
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
        guard let backing = buffer.imageBuffer else { trace.mark(.dropped); return }
        let displayStamp = (row[.displayTime] as? UInt64).map(Mono.ns(ticks:)).flatMap {
            $0 > 0 && $0 <= received ? $0 : nil
        }
        deliver(backing, current: current, stamp: displayStamp, empty: (row[.dirtyRects] as? NSArray)?.count == 0)
    }

    private func deliver(_ backing: CVPixelBuffer, current: Plan, stamp displayStamp: UInt64?, empty: Bool) {
        let spec = current.spec
        let received = Mono.ns
        guard CVPixelBufferGetPixelFormatType(backing) == config.pixelFormat,
            CVPixelBufferGetWidth(backing) == current.width, CVPixelBufferGetHeight(backing) == current.height
        else {
            // The old configuration may already have enqueued a surface.
            if current.after == 0 || received - min(received, current.after) > 1_000_000_000 {
                callbacks.snapshot.fail?(Fault.format)
            }
            return
        }
        let stamp = displayStamp ?? received
        guard stamp >= current.after else { return }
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
        guard let id = cursor.next(changed: current.first || !empty) else {
            trace.mark(.idle)
            return
        }
        let image: CVPixelBuffer
        do {
            if let scaler = current.scaler {
                guard let scaled = try scaler.convert(backing) else { trace.mark(.dropped); return }
                image = scaled
            } else { image = backing }
        } catch { callbacks.snapshot.fail?(Fault.hardware); return }
        if current.first { plan.withLock { $0.first = false } }
        if CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA { spec.tag(image) }
        if let displayStamp { trace.mark(.f1, id, at: displayStamp) } else { trace.mark(.failure, id, count: 6) }
        trace.mark(.f2, id, at: received)
        trace.mark(.captured, id)
        cb.deliver?(RawFrame(id: id, pixel: image, displayNS: stamp))
    }
}
#endif
