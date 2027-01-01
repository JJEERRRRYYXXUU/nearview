import AppKit
import ClientCore
import HostCore
import InputCore
import NativePeer
import MediaCore
import QuartzCore
import SharedProtocol
import SwiftUI
import TransportCore

/// Run the production viewer controls against a generated 1080p stream from
/// one disposable localhost peer. Never enumerate windows or grant input.
@MainActor private final class ViewerFixture: ObservableObject {
    let model: MacModel, pairing: Pairing
    private let suite = "NearviewViewerPreview." + UUID().uuidString
    private let defaults: UserDefaults
    private var server: Publisher?
    private var session: UInt64?
    private var firstLayer: CAMetalLayer?
    private var presentations = 0
    private let comparison = CommandLine.arguments.contains("--avfoundation")
    private let hevc = CommandLine.arguments.contains("--hevc")
    private var hostMetrics: SessionMetrics?

    init() throws {
        guard let defaults = UserDefaults(suiteName: suite) else { throw Fault.missing }
        self.defaults = defaults
        model = MacModel(defaults: defaults, reports: Preview.reports(.viewer))
        if Preview.studio && !Preview.session {
            pairing = try Preview.studioPairing(.mac, paired: Preview.ready || Preview.retry)
        } else if CommandLine.arguments.contains("--direct-home") {
            pairing = Pairing(.mac, vault: .inMemory(), engine: NativePeers.engine)
            pairing.selectDirect(true)
            guard pairing.direct else { throw Fault.validation }
        } else {
            pairing = try fixturePairing(.mac, paired: Preview.retry)
        }
    }
    func start() {
        guard Preview.enabled else { exit(1) }
        if Preview.session {
            do {
                let host = try DeviceIdentity.ephemeral()
                let spec = try VideoSpec(preset: hevc ? .hevcRealtime : .h264Realtime)
                if comparison { model.path = .sampleBuffer }
                pairing.peerText = host.pin.display
                pairing.pair()
                guard let key = pairing.identity else { throw Fault.missing }
                let trace = try Trace.session(record: false, role: "host")
                hostMetrics = trace.metrics
                let source = try SyntheticFrameSource(spec, trace: trace)
                let pub = try Publisher(
                    source: ToneSource(video: source), spec: spec, lan: .loopbackOnly, port: 0, identity: host,
                    peer: key.pin, trace: trace)
                server = pub
                model.host = LAN.loopbackOnly.address
                pub.onListening = { [weak self] port in
                    Task { @MainActor in
                        guard let self else { return }
                        self.model.connect(self.pairing, port: port)
                    }
                }
                pub.start()
            } catch { exit(2) }
        } else if Preview.retry && !Preview.studio {
            let address = [192, 168, 20, 2].map(String.init).joined(separator: ".")
            guard pairing.rename("Studio Mac") else { exit(35) }
            pairing.rememberConnection(route: .lan, address: address)
            model.restoreAddress(pairing)
            model.error = "Connection ended. Check the device codes and start sharing on the host."
        }
        Preview.snapshot(
            "viewer",
            inspect: { [self] window, theme in
                if Preview.session { await inspect(window: window, theme: theme) }
            },
            afterSnapshots: { [self] in
                guard Preview.studio, !Preview.session, CommandLine.arguments.contains("--sheets"),
                      let window = NSApp.windows.first(where: { $0.level == .normal && $0.isVisible }) else { return }
                let original = pairing.saved
                let originalRoute = pairing.direct
                for (label, file) in [("Settings", "settings"), ("Pair Computer", "pair-computer")] {
                    await Preview.pressToolbar(label, in: window)
                    try? await Task.sleep(for: .milliseconds(320))
                    guard let panel = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }),
                          let view = panel.contentView else { exit(66) }
                    Preview.write(view, name: file)
                    if label == "Settings", CommandLine.arguments.contains("--gestures") {
                        let area = panel.contentLayoutRect
                        if let tab = Preview.localControl("Gestures", in: panel) {
                            let frame = panel.convertFromScreen(tab.accessibilityFrame())
                            await Preview.click(NSPoint(x: frame.midX, y: frame.midY), in: panel)
                        } else {
                            await Preview.click(NSPoint(x: area.maxX - 108, y: area.maxY - 88), in: panel)
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                        Preview.write(view, name: "trackpad-settings")
                        _ = Preview.localControl("Natural Scrolling", in: panel)
                    }
                    guard let escape = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: panel.windowNumber, context: nil, characters: "\u{1B}",
                        charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) else { exit(67) }
                    _ = panel.performKeyEquivalent(with: escape)
                    try? await Task.sleep(for: .milliseconds(460))
                    guard !panel.isVisible, !pairing.busy, !model.busy,
                          original == pairing.saved, pairing.direct == originalRoute else { exit(68) }
                }
                print("Mac Settings and Pair toolbars opened and cancelled with Escape")
            },
            afterEscape: { [self] in
                let stopped =
                    model.geometry == nil && model.receiver == nil && model.status == "Disconnected"
                    && presentations > 0 && ((model.reports.snapshot().viewer?.presented ?? 0) > 0) == !comparison
                server?.stop()
                defaults.removePersistentDomain(forName: suite)
                return stopped
            })
    }
    private func surface(in view: NSView) -> CAMetalLayer? {
        if let video = view as? VideoCanvas {
            return video.layer?.sublayers?.compactMap { $0 as? CAMetalLayer }.first
        }
        for child in view.subviews {
            if let layer = surface(in: child) { return layer }
        }
        return nil
    }
    private func verifyDrawable(_ window: NSWindow, _ step: String) {
        guard !comparison else { return }
        guard let content = window.contentView, let layer = surface(in: content), firstLayer === layer else { exit(36) }
        let scale = window.backingScaleFactor
        let size = window.contentLayoutRect.size
        let native = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        print("Retina", step, "drawable", layer.drawableSize, "window", native, "scale", scale)
        guard layer.drawableSize == native, layer.contentsScale == scale else { exit(37) }
    }
    private func inspect(window: NSWindow, theme: String) async {
        if theme == "light" {
            for _ in 0..<100 {
                if let receiver = model.receiver, receiver.trace.total(comparison ? .f10 : .f11) >= 60,
                    let s = receiver.trace.metrics?.snapshot(for: .viewer), s.sourceFPS != nil,
                    comparison || (s.metalFPS != nil && s.latency(.source) != nil)
                {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if CommandLine.arguments.contains("--displays") {
                let capture = try! PixelSize(1920, 1080)
                model.quality = try? QualityStatus(preset: .sharpText, capture: capture, coded: capture,
                                                   ceilingMbps: 20, detail: .refined)
                model.receiver?.trace.features.quality.withLock { $0 = model.quality }
                model.displays = try? DisplayInventory(displays: [
                    DisplayInfo(id: 1, pixelWidth: 2880, pixelHeight: 1800, logicalWidth: 1440, logicalHeight: 900,
                                scaleFactor: 2, isPrimary: true, isActive: false, isBuiltIn: true),
                    DisplayInfo(id: 2, pixelWidth: 1920, pixelHeight: 1080, logicalWidth: 1920, logicalHeight: 1080,
                                scaleFactor: 1, isPrimary: false, isActive: true, isBuiltIn: false),
                ])
            }
            session = model.receiver?.session
            firstLayer = surface(in: window.contentView!)
            guard !model.showHUD, !model.syncToDisplay,
                comparison ? firstLayer == nil : firstLayer?.displaySyncEnabled == false
            else { exit(13) }
            verifyDrawable(window, "initial")
            model.chrome.reveal()
            try? await Task.sleep(for: .milliseconds(175))
            Preview.write(window.contentView!, name: "viewer-controls")
            if CommandLine.arguments.contains("--local-clicks") && CommandLine.arguments.contains("--displays")
                && !CommandLine.arguments.contains("--wide") {
                _ = Preview.localControl("Disconnect", in: window)
                _ = Preview.localControl("View", in: window)
                _ = Preview.localControl("Switch display", in: window)
                _ = Preview.localControl("Video quality", in: window)
                await Preview.pressLocal("Stats", in: window)
                guard model.showHUD else { exit(48) }
                verifyDrawable(window, "local HUD")
                await Preview.pressLocal("Stats", in: window)
                guard !model.showHUD else { exit(49) }
                await Preview.pressLocal("More", in: window)
                guard model.showOptions && !model.tools.optedIn else { exit(50) }
                verifyDrawable(window, "popover")
                model.showOptions = false
                try? await Task.sleep(for: .milliseconds(300))
                if CommandLine.arguments.contains("--gestures") {
                    model.showGestures = true
                    try? await Task.sleep(for: .milliseconds(500))
                    guard let panel = window.attachedSheet, let view = panel.contentView else { exit(69) }
                    Preview.write(view, name: "viewer-trackpad-guide")
                    verifyDrawable(window, "gesture guide")
                    guard let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                        characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
                    else { exit(70) }
                    _ = panel.performKeyEquivalent(with: escape)
                    try? await Task.sleep(for: .milliseconds(420))
                    guard !model.showGestures, !panel.isVisible, model.receiver?.session == session else { exit(71) }
                }
            }
            if CommandLine.arguments.contains("--pacing") {
                let cadence = FixtureCadence()
                cadence.begin(window)
                try? await Task.sleep(for: .milliseconds(1050))
                cadence.end("idle")
                cadence.begin(window)
                await Preview.shortcut("i", in: window)
                await Preview.shortcut("i", in: window)
                await Preview.shortcut("t", in: window)
                cadence.end("toolbar")
            }
            model.chrome.reveal()
            try? await Task.sleep(for: .milliseconds(DesktopChrome.idleMS + DesktopChrome.fadeMS / 2))
            Preview.write(window.contentView!, name: "viewer-fading")
            try? await Task.sleep(for: .milliseconds(230))
            guard !model.chrome.visible else { print("did not auto-hide", model.chrome); exit(38) }
            Preview.write(window.contentView!, name: "viewer-tab")
            verifyDrawable(window, "hidden")
            await Preview.shortcut("t", in: window)
            guard model.chrome.visible else { exit(39) }
            verifyDrawable(window, "restored")
            await Preview.shortcut("i", in: window)
            guard model.showHUD else { exit(14) }
            verifyDrawable(window, "HUD")
        } else if theme == "dark" {
            if comparison {
                guard let menu = NSApp.mainMenu?.item(withTitle: "Session")?.submenu else { exit(15) }
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
                guard menu.items.first(where: { $0.keyEquivalent == "v" })?.isEnabled == false else { exit(15) }
            } else {
                await Preview.shortcut("v", in: window)
                guard model.syncToDisplay && DisplaySyncPreference(defaults: defaults).enabled else { exit(15) }
            }
            try? await Task.sleep(for: .milliseconds(1050))
            await Preview.shortcut("e", in: window)
            guard model.reports.phase == .saved else { exit(16) }
        } else {
            verifyDrawable(window, "compact with HUD")
            await Preview.shortcut("i", in: window)
            guard !model.showHUD else { exit(17) }
            verifyDrawable(window, "compact")
            if !comparison { await Preview.shortcut("v", in: window) }
            await Preview.shortcut("i", in: window)
            await Preview.shortcut("e", in: window)
            verifyDrawable(window, "compact with report")
            guard model.showHUD && !model.syncToDisplay && !DisplaySyncPreference(defaults: defaults).enabled else {
                exit(18)
            }
        }
        guard let receiver = model.receiver, receiver.active, receiver.session == session, !model.interactive,
            let s = receiver.trace.metrics?.snapshot(for: .viewer), s.sourceFPS != nil,
            s.viewer?.hardware == true, s.host?.hardware == true, s.spec?.preset.hevc == hevc,
            let host = hostMetrics?.snapshot(for: .host), host.viewer?.hardware == true,
            host.latency(.rtt) != nil, host.latency(.encode) != nil,
            receiver.trace.total(comparison ? .f10 : .f11) > presentations
        else { exit(19) }
        guard model.tools.hasAudio, model.tools.muted, model.tools.canSync, !model.tools.optedIn,
            receiver.audio?.buffer.depthMS == 0, s.features.decoded >= 60,
            s.features.encoded > 0, !s.features.audioUnavailable, host.features.decoded > 0,
            (s.pipeline.host?.codecUS ?? 0) > 0, (host.pipeline.viewer?.codecUS ?? 0) > 0,
            !s.pipeline.datagrams, !receiver.negotiated.contains(.feedbackStreamV1)
        else { exit(25) }
        if comparison {
            guard
                s.viewer?.display == .sampleBuffer && s.metalFPS == nil && s.latency(.source) == nil
                    && receiver.trace.total(.f11) == 0 && !model.syncToDisplay
            else { exit(23) }
        } else {
            guard let layer = surface(in: window.contentView!), firstLayer === layer,
                layer.displaySyncEnabled == model.syncToDisplay, s.metalFPS != nil, s.latency(.source) != nil
            else { exit(24) }
        }
        presentations = receiver.trace.total(comparison ? .f10 : .f11)
        print(
            "Viewer", theme, comparison ? "AVFoundation submissions" : "Metal presentations",
            presentations, s.spec?.codecLabel ?? "—", s.viewer?.display.label ?? "—")
    }
}

/// Main-thread delivery only. Does not claim panel scanout or optical latency.
@MainActor private final class FixtureCadence: NSObject {
    private var timestamps = [CFTimeInterval]()
    private var link: CADisplayLink?
    func begin(_ window: NSWindow) {
        timestamps.removeAll()
        link = window.contentView?.displayLink(target: self, selector: #selector(tick))
        link?.add(to: .main, forMode: .common)
    }
    @objc private func tick() { timestamps.append(CACurrentMediaTime()) }
    func end(_ label: String) {
        link?.invalidate()
        link = nil
        let deltas = zip(timestamps, timestamps.dropFirst()).map { ($1 - $0) * 1000 }.sorted()
        guard deltas.count >= 15 else { exit(40) }
        let median = deltas[deltas.count / 2]
        print("Display link", label, deltas.count, "median, p95, max ms",
              median, deltas[Int(Double(deltas.count - 1) * 0.95)], deltas.last!,
              "over 1.5x", deltas.filter { $0 > 1.5 * median }.count)
    }
}

@main struct FixtureViewer: App {
    @StateObject private var fixture = try! ViewerFixture()
    var body: some Scene {
        Window("Nearview Viewer", id: "viewer") {
            ThemePreview {
                MacViewer(model: fixture.model, pairing: fixture.pairing)
            }.onAppear { fixture.start() }
        }.commands { ViewerCommands(model: fixture.model) }
    }
}
