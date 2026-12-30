import AppKit
import ClientCore
import HostCore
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
        pairing = try fixturePairing(.mac, paired: Preview.retry)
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
        } else if Preview.retry {
            model.host = LAN.loopbackOnly.address
            model.error = "Connection ended. Check the device codes and start sharing on the host."
        }
        Preview.snapshot(
            "viewer",
            inspect: { [self] window, theme in
                if Preview.session { await inspect(window: window, theme: theme) }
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
            await Preview.shortcut("i", in: window)
            guard model.showHUD else { exit(14) }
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
            await Preview.pressToolbar("Show Telemetry HUD", in: window)
            guard !model.showHUD else { exit(17) }
            if !comparison { await Preview.pressToolbar("VSync", in: window) }
            await Preview.pressToolbar("Show Telemetry HUD", in: window)
            await Preview.pressToolbar("Export Session Report", in: window)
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
