#if os(macOS)
import AppKit
import CoreImage
import MediaCore
import SharedProtocol

/// Visible synthetic target. The click count is a local test event ID, independent of actual text or key values.
@MainActor public final class BenchmarkWindow: NSWindowController, NSWindowDelegate {
    private final class Target: NSView {
        var trigger: (() -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { trigger?() }
        override func keyDown(with event: NSEvent) { if !event.isARepeat { trigger?() } }
    }
    private let source: SyntheticFrameSource
    private let trace: Trace
    private var event: UInt64 = 0
    private let target = Target()
    private let queued = Locked(false)
    public init(trace: Trace) throws {
        self.trace = trace
        source = try SyntheticFrameSource(VideoSpec())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Nearview · Input target"
        window.isReleasedWhenClosed = false
        target.wantsLayer = true
        target.layer?.contentsGravity = .resizeAspect
        target.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = target
        window.contentAspectRatio = NSSize(width: 16, height: 9)
        target.trigger = { [weak self] in
            guard let self else { return }
            event += 1
            trace.mark(.i3, event: event)
            source.input(eventID: event)
            trace.mark(.i4, event: event)
        }
        window.delegate = self
        window.center()
    }
    required init?(coder: NSCoder) { nil }
    public static func standalone(check: Bool = false) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(check ? .accessory : .regular)
        let target = try BenchmarkWindow(trace: Trace())
        DispatchQueue.main.async {
            target.run()
            if check {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    if target.window?.isVisible == true && target.target.layer?.contents != nil {
                        target.target.trigger?()
                    }
                    target.close()
                }
            } else {
                app.activate()
            }
        }
        withExtendedLifetime(target) { app.run() }
        if check {
            guard target.event == 1 else {
                throw CheckError("Manual target failed to draw or accept its in-process trigger")
            }
            print("Manual window drew a synthetic frame and accepted a local test trigger")
        }
    }
    public func run() {
        showWindow(nil)
        window?.makeFirstResponder(target)
        let context = CIContext()
        let gate = queued
        Task { [weak self] in
            try? await self?.source.start(
                deliver: { [weak self] frame in
                    guard
                        gate.withLock({ busy in
                            if busy { return false }
                            busy = true
                            return true
                        })
                    else { return }
                    let image = CIImage(cvPixelBuffer: frame.pixel)
                    let cg = context.createCGImage(image, from: image.extent)
                    DispatchQueue.main.async {
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        self?.target.layer?.contents = cg
                        CATransaction.commit()
                        gate.withLock { $0 = false }
                    }
                },
                failure: { [weak self] _ in
                    DispatchQueue.main.async { self?.close() }
                })
        }
    }
    public func windowWillClose(_ notification: Notification) {
        Task { [source] in await source.stop() }
        let app = NSApplication.shared
        app.stop(nil)
        // Wake AppKit's local event loop after a programmatic close.
        if let wake = NSEvent.otherEvent(
            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            subtype: 0, data1: 0, data2: 0)
        {
            app.postEvent(wake, atStart: true)
        }
    }
}
#endif
