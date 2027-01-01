import AVFoundation
import CoreVideo
import QuartzCore
import SharedProtocol
import SwiftUI

#if os(macOS)
import AppKit
public typealias PlatformView = NSView
#else
import UIKit
public typealias PlatformView = UIView
#endif

public struct PresentationSettings: Equatable, Sendable {
    public enum Drawables: Int, Sendable {
        case two = 2
        case three = 3
    }
    public let drawables: Drawables
    public let synchronized: Bool
    public init(drawables: Drawables = .three, synchronized: Bool = true) {
        self.drawables = drawables
        self.synchronized = synchronized
    }
    #if os(macOS)
    // Measured on windowed Mac Metal. A viewer can turn synchronization
    // back on if the lower latency setting shows tearing on its display.
    public static let standard = PresentationSettings(drawables: .two, synchronized: false)
    #else
    public static let standard = PresentationSettings(drawables: .two)
    #endif
    public static func preferredRate(maximum: Int) -> Float { Float(min(120, max(30, maximum))) }
}

#if os(macOS)
public struct DisplaySyncPreference {
    private static let key = "Nearview.displaySyncEnabled"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    public var enabled: Bool {
        get { defaults.bool(forKey: Self.key) }
        nonmutating set { defaults.set(newValue, forKey: Self.key) }
    }
}
#endif

/// Keep a ProMotion rate request alive during incoming video. Only the first
/// submission in a burst needs to schedule a wake-up on the main actor.
public struct RefreshDemand: Sendable {
    private var last: UInt64?
    public init() {}
    public mutating func submitted(at now: UInt64) -> Bool {
        let wake = last == nil
        last = now
        return wake
    }
    public mutating func active(at now: UInt64) -> Bool {
        guard let last else { return false }
        if now >= last, now - last >= 250_000_000 {
            self.last = nil
            return false
        }
        return true
    }
}

@MainActor public final class VideoCanvas: PlatformView {
    #if os(macOS)
    private var requestedSync: Bool?
    #endif
    private let inbox: FrameMailbox, trace: Trace
    private let metal: MetalRenderer?, control: SampleRenderer?
    private let surface: CALayer
    private var link: CADisplayLink?
    private var idleTicks = 0
    private var pump: PresentationPump?
    private let crop = Locked<RetinaLayout?>(nil)
    private let coded: Geometry?
    private var lastLayout: RetinaLayout?
    private var subscriber: UInt64 = 0
    private var contentFrame: CGRect?
    fileprivate func updateContent(_ rect: CGRect?) {
        guard contentFrame != rect else { return }
        contentFrame = rect
        #if os(macOS)
        needsLayout = true
        #else
        setNeedsLayout()
        #endif
    }
    #if os(iOS)
    #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
    private let demand = Locked<RefreshDemand?>(nil)
    private var lastDisplayTick: CFTimeInterval?
    #endif
    // Share only immutable shader state. Image caches, queues, drawables and
    // frame references are still owned by a single canvas.
    private static var phonePipeline: MTLRenderPipelineState?
    public static func preparePhoneMetal() async throws {
        guard phonePipeline == nil else { return }
        phonePipeline = try await Task.detached(priority: .userInitiated) {
            guard let device = MTLCreateSystemDefaultDevice() else { throw Fault.hardware }
            return try MetalRenderer.compile(on: device)
        }.value
    }
    #endif
    private var failure: (() -> Void)?
    private var cleared = false
    private let paced: Bool
    private final class Tick: NSObject {
        weak var owner: VideoCanvas?
        @MainActor @objc func draw() { owner?.drawLatest() }
    }
    private let tick = Tick()
    public init(
        mailbox: FrameMailbox, path: RenderPath, trace: Trace, paced: Bool = false,
        settings: PresentationSettings = .standard, coded: Geometry? = nil, failure: (() -> Void)? = nil
    ) {
        self.coded = coded
        inbox = mailbox
        self.trace = trace
        self.failure = failure
        self.paced = paced
        #if os(iOS)
        let prepared = Self.phonePipeline
        #else
        let prepared: MTLRenderPipelineState? = nil
        #endif
        if path == .metal, let gpu = try? MetalRenderer(prepared: prepared) {
            metal = gpu
            control = nil
            let layer = CAMetalLayer()
            layer.device = gpu.device
            layer.pixelFormat = .bgra8Unorm
            layer.framebufferOnly = true
            layer.maximumDrawableCount = settings.drawables.rawValue
            layer.presentsWithTransaction = false
            #if os(macOS)
            layer.displaySyncEnabled = settings.synchronized
            requestedSync = settings.synchronized
            trace.metrics?.setDisplay(layer.displaySyncEnabled ? .on : .off)
            #endif
            layer.allowsNextDrawableTimeout = true
            layer.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
            surface = layer
        } else if path == .sampleBuffer {
            let player = SampleRenderer()
            control = player
            surface = player.layer
            trace.metrics?.setDisplay(.sampleBuffer)
            metal = nil
        } else {
            // A requested Metal run must never silently become an AVFoundation measurement.
            metal = nil
            control = nil
            surface = CALayer()
        }
        super.init(frame: .zero)
        #if os(macOS)
        wantsLayer = true
        layer?.addSublayer(surface)
        #else
        layer.addSublayer(surface)
        isUserInteractionEnabled = false
        #endif
        tick.owner = self
        if metal == nil && control == nil {
            trace.mark(.failure, count: 3)
            DispatchQueue.main.async { [weak self] in self?.failure?() }
            return
        }
        let arm: () -> Void = { [weak self] in DispatchQueue.main.async { self?.wake() } }
        if let metal, let layer = surface as? CAMetalLayer {
            #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
            let activity = demand
            #endif
            let crop = self.crop
            let mailbox = self.inbox
            pump = PresentationPump(
                inbox: inbox, trace: trace, paced: paced, arm: arm,
                failure: { [weak self] in
                    DispatchQueue.main.async { self?.failure?() }
                },
                redraw: {
                    guard let drawable = layer.nextDrawable() else { return nil }
                    return { frame, _ in
                        try metal.draw(frame, to: drawable.texture, drawable: drawable, trace: nil, layout: crop.snapshot,
                                       stillCurrent: { mailbox.isLatest(frame.id) })
                    }
                },
                acquire: {
                    guard let drawable = layer.nextDrawable() else { return nil }
                    return { frame, completion in
                        let sent = try metal.draw(
                            frame, to: drawable.texture, drawable: drawable, trace: trace,
                            event: frame.eventID, layout: crop.snapshot,
                            stillCurrent: { mailbox.isLatest(frame.id) }, onPresentation: completion)
                        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
                        if sent, activity.withLock({ $0?.submitted(at: Mono.ns) == true }) { arm() }
                        #endif
                        return sent
                    }
                })
        } else {
            subscriber = inbox.bind(arm)
        }
    }
    public required init?(coder: NSCoder) { nil }
    #if os(macOS)
    public func setDisplaySync(_ enabled: Bool) {
        guard !cleared, requestedSync != enabled, let layer = surface as? CAMetalLayer else { return }
        requestedSync = enabled
        pump?.setDisplaySync(enabled, on: layer)
    }
    public override func layout() {
        super.layout()
        fit(scale: window?.backingScaleFactor ?? 1)
    }
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pump?.setVisible(false)
        link?.invalidate()
        link = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(visibility(_:)), name: NSWindow.didChangeOcclusionStateNotification,
                object: window)
            if paced || control != nil { install(displayLink(target: tick, selector: #selector(Tick.draw))) }
            fit(scale: window.backingScaleFactor)
        }
    }
    @objc private func visibility(_ notification: Notification) {
        if window?.occlusionState.contains(.visible) == true {
            refreshVisibility()
        } else {
            pump?.setVisible(false)
            if trace.total(.f10) > 0 { trace.mark(.failure, count: 7) }
            link?.isPaused = true
        }
    }
    #else
    public override func layoutSubviews() {
        super.layoutSubviews()
        fit(scale: window?.windowScene?.screen.scale ?? traitCollection.displayScale)
    }
    public override func didMoveToWindow() {
        super.didMoveToWindow()
        pump?.setVisible(false)
        link?.invalidate()
        link = nil
        var needsLink = paced || control != nil
        #if !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        let highRate = metal != nil && !paced && (window?.windowScene?.screen.maximumFramesPerSecond ?? 60) > 60
        demand.withLock { $0 = highRate ? RefreshDemand() : nil }
        lastDisplayTick = nil
        needsLink = needsLink || highRate
        #endif
        if window != nil {
            if needsLink { install(CADisplayLink(target: tick, selector: #selector(Tick.draw))) }
            fit(scale: window?.windowScene?.screen.scale ?? traitCollection.displayScale)
        }
    }
    #endif
    private func install(_ value: CADisplayLink) {
        #if os(iOS)
        let ceiling = PresentationSettings.preferredRate(
            maximum: window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
        #else
        let ceiling: Float = 60
        #endif
        value.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: ceiling, preferred: ceiling)
        value.add(to: .main, forMode: .common)
        link = value
    }
    private func fit(scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if os(iOS)
        if scale > 0, contentScaleFactor != scale { contentScaleFactor = scale }
        let desktop = contentFrame ?? bounds
        #else
        let desktop: CGRect
        if let contentFrame {
            desktop = contentFrame
        } else if let coded {
            desktop = AVMakeRect(aspectRatio: CGSize(width: coded.width, height: coded.height), insideRect: bounds)
        } else {
            desktop = bounds
        }
        #endif
        surface.contentsScale = scale
        var changed = false
        if let layer = surface as? CAMetalLayer {
            // During a transient empty layout, keep the last drawable intact.
            // A fitted content rectangle is never a valid Metal layer frame.
            if let layout = RetinaLayout(bounds: bounds, content: desktop, scale: scale) {
                changed = lastLayout != layout
                lastLayout = layout
                if changed { crop.withLock { $0 = layout } }
                layer.frame = layout.frame
                if layer.drawableSize != layout.pixels { layer.drawableSize = layout.pixels }
            }
        } else {
            #if os(macOS)
            // The input view and shader use top-left coordinates. The
            // fallback sample layer uses AppKit's bottom-left coordinates.
            surface.frame = isFlipped ? desktop : CGRect(x: desktop.minX, y: bounds.maxY - desktop.maxY,
                                                         width: desktop.width, height: desktop.height)
            #else
            surface.frame = desktop
            #endif
        }
        CATransaction.commit()
        refreshVisibility()
        if changed { pump?.layoutChanged() }
    }
    private var ready: Bool {
        guard !cleared, window != nil, bounds.width > 0, bounds.height > 0 else { return false }
        #if os(macOS)
        return window?.isVisible == true && window?.occlusionState.contains(.visible) == true
        #else
        return true
        #endif
    }
    private func refreshVisibility() {
        pump?.setVisible(ready)
        if !ready { link?.isPaused = true } else if inbox.pendingID != nil { wake() }
    }
    private func wake() {
        guard ready else {
            pump?.setVisible(false)
            return
        }
        idleTicks = 0
        link?.isPaused = false
    }
    private func drawLatest() {
        guard ready else {
            link?.isPaused = true
            return
        }
        #if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
        // This link requests cadence only. Never hold a decoded frame for a tick.
        if !paced, metal != nil, let link {
            guard demand.withLock({ $0?.active(at: Mono.ns) == true }) else {
                lastDisplayTick = nil
                link.isPaused = true
                return
            }
            if trace.recordsSamples, let previous = lastDisplayTick {
                let delta = link.timestamp - previous
                if delta >= 0.000001, delta <= 30 {
                    trace.mark(.displayInterval, count: Int((delta * 1e6).rounded()))
                }
            }
            lastDisplayTick = link.timestamp
            return
        }
        #endif
        guard inbox.pendingID != nil else {
            idleTicks += 1
            if idleTicks >= 2 { link?.isPaused = true }
            return
        }
        idleTicks = 0
        if let pump {
            pump.pulse()
            return
        }
        guard let control, let frame = inbox.pop(consumer: subscriber) else { return }
        do {
            if try !control.enqueue(frame, trace: trace) {
                inbox.restore(frame, consumer: subscriber)
            }
        } catch {
            trace.mark(.failure, frame.id, count: 3)
            failure?()
        }
    }
    /// SwiftUI keeps this view for one immutable session and geometry. Update
    /// the action and live sync setting without rebuilding the layer.
    fileprivate func refreshFailureAction(_ action: @escaping () -> Void) {
        guard !cleared else { return }
        failure = action
    }
    public func clear() {
        guard !cleared else { return }
        cleared = true
        // A queued render failure must not tear down a replacement session.
        failure = nil
        pump?.stop()
        if subscriber != 0 { inbox.unbind(subscriber) }
        #if os(macOS)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        #endif
        pump?.setVisible(false)
        link?.invalidate()
        link = nil
        control?.clear()
        tick.owner = nil
        surface.removeFromSuperlayer()
    }
    deinit {
        pump?.stop()
        link?.invalidate()
    }
}
public struct VideoSurface {
    public let mailbox: FrameMailbox, path: RenderPath, trace: Trace
    let onFailure: () -> Void
    let coded: Geometry?
    let contentFrame: CGRect?
    let settings: PresentationSettings
    public init(
        mailbox: FrameMailbox, path: RenderPath, trace: Trace, settings: PresentationSettings = .standard,
        coded: Geometry? = nil, contentFrame: CGRect? = nil, onFailure: @escaping () -> Void
    ) {
        self.mailbox = mailbox
        self.path = path
        self.trace = trace
        self.onFailure = onFailure
        self.coded = coded
        self.contentFrame = contentFrame
        self.settings = settings
    }
}
#if os(macOS)
extension VideoSurface: NSViewRepresentable {
    public func makeNSView(context: Context) -> VideoCanvas {
        VideoCanvas(mailbox: mailbox, path: path, trace: trace, settings: settings, coded: coded, failure: onFailure)
    }
    public func updateNSView(_ view: VideoCanvas, context: Context) {
        view.updateContent(contentFrame)
        view.refreshFailureAction(onFailure)
        view.setDisplaySync(settings.synchronized)
    }
    public static func dismantleNSView(_ view: VideoCanvas, coordinator: ()) { view.clear() }
}
#else
extension VideoSurface: UIViewRepresentable {
    public func makeUIView(context: Context) -> VideoCanvas {
        VideoCanvas(mailbox: mailbox, path: path, trace: trace, settings: settings, coded: coded, failure: onFailure)
    }
    public func updateUIView(_ view: VideoCanvas, context: Context) {
        view.updateContent(contentFrame)
        view.refreshFailureAction(onFailure)
    }
    public static func dismantleUIView(_ view: VideoCanvas, coordinator: ()) { view.clear() }
}
#endif
