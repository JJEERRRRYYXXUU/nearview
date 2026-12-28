#if os(macOS)
import AppKit
import ClientCore
import Metal
import QuartzCore
import SharedProtocol

/// Alternate measured path. CAMetalDisplayLink supplies a drawable directly.
/// Never call nextDrawable on this layer, or let this control stand in for the
/// production immediate-submission path when qualifying the renderer.
@MainActor final class DisplayLinkControl: NSView, CAMetalDisplayLinkDelegate {
    private let video = CAMetalLayer(), renderer: MetalRenderer, mailbox: FrameMailbox, trace: Trace
    private var link: CAMetalDisplayLink?
    private var consumer: UInt64 = 0
    init(mailbox: FrameMailbox, trace: Trace, settings: PresentationSettings) throws {
        self.mailbox = mailbox
        self.trace = trace
        renderer = try MetalRenderer()
        super.init(frame: .zero)
        wantsLayer = true
        consumer = mailbox.bind(nil)
        video.device = renderer.device
        video.pixelFormat = .bgra8Unorm
        video.framebufferOnly = true
        video.presentsWithTransaction = false
        video.maximumDrawableCount = settings.drawables.rawValue
        video.displaySyncEnabled = settings.synchronized
        video.colorspace = CGColorSpace(name: CGColorSpace.itur_709)
        layer?.addSublayer(video)
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 1
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        video.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 0 && size.height > 0 && video.drawableSize != size { video.drawableSize = size }
        CATransaction.commit()
    }
    func start() {
        let request = CAMetalDisplayLink(metalLayer: video)
        let hz = PresentationSettings.preferredRate(maximum: window?.screen?.maximumFramesPerSecond ?? 60)
        request.preferredFrameLatency = 1
        request.preferredFrameRateRange = CAFrameRateRange(minimum: min(hz, 60), maximum: hz, preferred: hz)
        request.delegate = self
        request.add(to: .main, forMode: .common)
        link = request
    }
    nonisolated func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        MainActor.assumeIsolated {
            guard self.link === link, window?.occlusionState.contains(.visible) == true,
                let frame = mailbox.pop(consumer: consumer)
            else { return }
            do {
                if try !renderer.draw(
                    frame, to: update.drawable.texture, drawable: update.drawable,
                    trace: trace, event: frame.eventID)
                {
                    mailbox.restore(frame, consumer: consumer)
                }
            } catch { trace.mark(.failure, frame.id, count: 3) }
        }
    }
    func clear() {
        link?.invalidate()
        link = nil
        mailbox.unbind(consumer)
        video.removeFromSuperlayer()
    }
}
#endif
