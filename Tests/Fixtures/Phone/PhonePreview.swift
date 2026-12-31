#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit
import QuartzCore
import ClientCore
import SharedProtocol
import MediaCore
import InputCore

/// Local UIKit fallback when a simulator runtime is unavailable. Only draws this fixture view.
@main struct PreviewApp: App {
    @StateObject private var model = PhoneModel()
    private let center = NotificationCenter()
    var body: some Scene {
        WindowGroup {
            Color.clear.modifier(PrivacyEvents(model: model, center: center))
                .onAppear { PhonePreview.run(model, center: center) }
        }
    }
}
@MainActor enum PhonePreview {
    private final class FixtureInjector: InputInjector {
        var received = [Injection]()
        func apply(_ event: Injection) -> Bool {
            received.append(event)
            return true
        }
    }
    private static func checkInput() throws {
        let sink = FixtureInjector()
        let trace = try Trace()
        let now = Mono.ns
        let host = try InputAuthority(session: 11, geometry: 12, injector: sink, trace: trace)
        let sender = RemoteController(session: 11, trace: trace) { p in host.receive(p, now: now + 100, permitted: true)
        }
        sender.setGeometry(12)
        let input = PhoneInput()
        input.use(sender)
        input.click(secondary: false)
        guard sink.received.isEmpty else { throw Fault.validation }
        try sender.receive(host.enableLocally(now: now, permitted: true))
        input.handleKey(4, flags: .shift, down: true)
        input.handleKey(4, flags: .shift, down: false)
        guard sink.received == [.key(225, true), .key(4, true), .key(4, false), .key(225, false)], host.held == 0 else {
            throw Fault.validation
        }
        input.toggle(224)
        input.handleKey(224, flags: .control, down: true)
        input.toggle(224)
        input.handleKey(224, flags: [], down: false)
        guard sink.received.suffix(2) == [.key(224, true), .key(224, false)] else { throw Fault.validation }
        input.move(CGPoint(x: 10, y: 20), scroll: false)
        input.move(CGPoint(x: 5, y: -8), scroll: true)
        input.click(secondary: true)
        guard
            sink.received.suffix(4) == [
                .move(10, 20), .scroll(5, -8), .button(.secondary, true), .button(.secondary, false),
            ]
        else { throw Fault.validation }
        input.mode = .direct
        let geometry = try Geometry(12, width: 1920, height: 1080)
        let viewport = try Viewport(size: CGSize(width: 400, height: 800), geometry: geometry)
        guard !input.position(CGPoint(x: 10, y: 5), in: viewport), input.position(CGPoint(x: 200, y: 400), in: viewport)
        else { throw Fault.validation }
        input.toggleDrag()
        guard input.dragging, host.held == 1 else { throw Fault.validation }
        input.releaseLocal()
        guard let typing = TypingSession(sender) else { throw Fault.validation }
        guard typing.sendDraft("Hello 你好"), sink.received.last == .text("Hello 你好"), host.held == 0 else {
            throw Fault.validation
        }
        sender.invalidate()
        input.use(nil)
        guard !typing.sendDraft("x"), !input.dragging else { throw Fault.validation }
    }
    private static func metalLayer(in view: UIView) -> CAMetalLayer? {
        if let canvas = view as? VideoCanvas {
            return canvas.layer.sublayers?.compactMap { $0 as? CAMetalLayer }.first
        }
        for subview in view.subviews {
            if let result = metalLayer(in: subview) { return result }
        }
        return nil
    }
    static func run(_ policy: PhoneModel, center: NotificationCenter) {
        guard ProcessInfo.processInfo.arguments.contains("--fixture") else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
                let window = scene.windows.first(where: \.isKeyWindow), let parent = window.rootViewController
            else { exit(3) }
            do {
                try checkInput()
                let portrait = CGSize(width: 393, height: 852)
                let landscape = CGSize(width: 852, height: 393)
                let narrow = CGSize(width: 375, height: 812)
                let source = try SyntheticFrameSource(VideoSpec())
                let geometry = try Geometry(11, width: 1920, height: 1080)
                for (name, size, theme, scale) in [
                    ("portrait", portrait, ColorScheme.light, DynamicTypeSize.large),
                    ("landscape", landscape, ColorScheme.dark, DynamicTypeSize.large),
                    ("large", narrow, ColorScheme.dark, DynamicTypeSize.xxxLarge),
                    ("retry", portrait, ColorScheme.light, DynamicTypeSize.large),
                    ("trackpad", portrait, ColorScheme.light, DynamicTypeSize.large),
                    ("direct", landscape, ColorScheme.dark, DynamicTypeSize.large),
                    ("text", narrow, ColorScheme.dark, DynamicTypeSize.xxxLarge),
                    ("zoom", portrait, ColorScheme.light, DynamicTypeSize.large),
                ] {
                    let model = PhoneModel()
                    await model.prepareRenderer()
                    guard model.rendererReady else { exit(8) }
                    model.address = "192.0.2.24"  // Documentation address, never contacted.
                    let content: AnyView
                    let trace = try Trace()
                    let displaysVideo = ["trackpad", "direct", "text", "zoom"].contains(name)
                    if displaysVideo {
                        model.interactive = name != "zoom"
                        if name == "zoom" { for _ in 0..<3 { model.viewport.zoomIn() } }
                        model.input.mode = name == "direct" ? .direct : .trackpad
                        if name == "text" { model.input.openKeyboard() }
                        model.info = "HW · 2.1 ms RTT · 73%"
                        let inbox = FrameMailbox()
                        inbox.submit(try source.frame(id: 40))
                        content = AnyView(
                            RemoteScreen(
                                model: model, input: model.input, mailbox: inbox, trace: trace, geometry: geometry
                            ))
                    } else {
                        if name == "retry" { model.message = "Check the pairing codes, Wi-Fi and host sharing status." }
                        content = AnyView(
                            ConnectPhone(
                                model: model, pairing: try fixturePairing(.phone, paired: name == "retry")))
                    }
                    let sample = content.allowsHitTesting(false).environment(\.colorScheme, theme).environment(
                        \.dynamicTypeSize, scale
                    )
                    .transaction { if theme == .dark { $0.disablesAnimations = true } }
                    let child = UIHostingController(rootView: sample)
                    child.overrideUserInterfaceStyle = theme == .light ? .light : .dark
                    parent.addChild(child)
                    parent.view.addSubview(child.view)
                    child.view.frame = CGRect(origin: .zero, size: size)
                    child.didMove(toParent: parent)
                    child.view.layoutIfNeeded()
                    try? await Task.sleep(nanoseconds: 375_000_000)
                    if displaysVideo {
                        guard let layer = metalLayer(in: child.view),
                            layer.contentsScale == child.view.traitCollection.displayScale,
                            layer.drawableSize.width == (layer.bounds.width * layer.contentsScale).rounded(),
                            layer.drawableSize.height == (layer.bounds.height * layer.contentsScale).rounded(),
                            layer.drawableSize.width > 0 && layer.drawableSize.height > 0,
                            trace.total(.f10) >= 1, trace.total(.f10) <= 3, trace.total(.gpuDone) >= 1
                        else { exit(8) }
                    }
                    let renderer = UIGraphicsImageRenderer(size: size)
                    let png = renderer.pngData { _ in
                        child.view.drawHierarchy(in: child.view.bounds, afterScreenUpdates: true)
                    }
                    try png.write(to: URL(fileURLWithPath: ".build/phone-" + name + ".png"))
                    child.willMove(toParent: nil)
                    child.view.removeFromSuperview()
                    child.removeFromParent()
                }
                // Send lifecycle signals through a private notification center to the production handlers.
                policy.foreground()
                center.post(name: UIApplication.willResignActiveNotification, object: nil)
                guard policy.veiled, let shield = window.subviews.last, shield.accessibilityLabel == "Nearview locked",
                    shield.bounds.size == window.bounds.size, shield.backgroundColor != nil
                else { exit(5) }
                center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
                guard window.subviews.last === shield && shield.isOpaque && shield.accessibilityViewIsModal else {
                    exit(7)
                }
                for notification in [
                    UIApplication.didEnterBackgroundNotification,
                    UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification,
                ] {
                    policy.foreground()
                    center.post(name: notification, object: nil)
                    guard policy.veiled, window.subviews.last?.accessibilityLabel == "Nearview locked" else { exit(9) }
                }
                policy.foreground()
                guard !policy.veiled, shield.superview == nil, policy.receiver == nil, !policy.interactive else {
                    exit(6)
                }
                exit(0)
            } catch { exit(4) }
        }
    }
}
#endif
