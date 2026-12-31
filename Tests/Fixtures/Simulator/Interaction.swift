#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import InputCore
import MediaCore
import SharedProtocol
import SwiftUI

/// Test-only host for XCUITest. The real controls operate on a mock authority
/// with a fixed lease clock. No network, system input or real pasteboard.
private final class TouchSink: InputInjector {
    var received = [Injection]()
    func apply(_ event: Injection) -> Bool {
        received.append(event)
        return true
    }
}

@MainActor private final class TouchSession: ObservableObject {
    let geometry = try! Geometry(12, width: 1920, height: 1080)
    let trace = try! Trace(), inbox = FrameMailbox()
    private let sink = TouchSink()
    private let time = Mono.ns
    private lazy var authority = try! InputAuthority(session: 11, geometry: 12, injector: sink, trace: trace)
    private lazy var sender = RemoteController(session: 11, trace: trace) { [weak self] packet in
        guard let self else { return false }
        return self.authority.receive(packet, now: self.time + 100, permitted: true)
    }
    private var precision: Bool { ProcessInfo.processInfo.arguments.contains("--precision") }
    private var selected: UInt32 = 1
    func select(_ id: UInt32, in model: PhoneModel) {
        selected = id
        model.viewport = ViewportState()
        model.displays = try! DisplayInventory(displays: [
            DisplayInfo(id: 1, pixelWidth: 2880, pixelHeight: 1800, logicalWidth: 1440, logicalHeight: 900,
                        scaleFactor: 2, isPrimary: true, isActive: id == 1, isBuiltIn: true),
            DisplayInfo(id: 2, pixelWidth: 1920, pixelHeight: 1080, logicalWidth: 1920, logicalHeight: 1080,
                        scaleFactor: 1, isPrimary: false, isActive: id == 2, isBuiltIn: false),
        ])
    }
    func selectQuality(_ preset: ViewingQuality, in model: PhoneModel) {
        let capture = try! PixelSize(1920, 1080)
        model.quality = try! QualityStatus(
            preset: preset, capture: capture, coded: capture.fitted(preset),
            ceilingMbps: preset.ceilingMbps, detail: preset == .dataSaver ? .off : .refined)
        trace.features.quality.withLock { $0 = model.quality }
    }
    @Published var loaded = false
    @Published var proof = ""

    func prepare(_ model: PhoneModel) async throws {
        let checks = ProcessInfo.processInfo.arguments
        if checks.contains(where: { $0.hasPrefix("mock-ax5") }) {
            guard UIApplication.shared.preferredContentSizeCategory == .accessibilityExtraExtraExtraLarge else {
                proof = "AX5 is disabled"
                return
            }
        }
        if checks.contains(where: { $0.hasSuffix("-reduce") }) && !UIAccessibility.isReduceMotionEnabled {
            proof = "Reduce Motion is disabled"
            return
        }
        await model.prepareRenderer()
        let video = try SyntheticFrameSource(VideoSpec())
        inbox.submit(try video.frame(id: 3))
        let clipboard = ClipboardChannel(trace: trace)
        clipboard.bind(session: 11, negotiated: .clipboardTextV1) { $0.kind == .textConsent }
        trace.features.path.receive(
            try PathStatistics(
                link: .wan, targetKbps: 2800, latestUS: 98_000, minimumUS: 81_000,
                smoothedUS: 95_000, jitterUS: 8400, freshnessDrops: 52))
        let host = AudioMeter()
        host.connected(true)
        host.capture(nonSilent: 410)
        host.sent()
        trace.features.audio.connected(true)
        trace.features.audio.received()
        trace.features.audio.decoded()
        trace.features.audio.output(running: true, route: .speaker, sampleRate: 48_000, rendered: 480, audible: 399)
        trace.features.audio.receive(host.local!)
        model.highRTT = true
        model.info = "HW · WAN · 98.0 ms RTT"
        model.shortInfo = "WAN · 98.0 ms"
        model.tools.attach(
            clipboard, audio: try AudioPlayback(trace: trace, useDevice: false),
            statistics: trace.features)
        if precision {
            select(1, in: model)
            selectQuality(.sharpText, in: model)
        }
        loaded = true
    }
    func grant(_ model: PhoneModel) {
        sender.setGeometry(12)
        try! sender.receive(Packet(.pipeline, session: 11, id: 1, body: trace.features.pipeline.local().wire))
        let grant = try! authority.enableLocally(now: time, permitted: true)
        try! sender.receive(grant)
        var token = Reader(grant.body)
        let center = try! CursorSample(x: 0.42, y: 0.52, width: 1920, height: 1080, through: 0)
        try! sender.receive(Packet(.cursor, session: 11, id: token.read(UInt64.self), body: center.wire))
        model.reflect(sender)
        model.info = "Mock input"
        if precision {
            // Exercise the same key and inferred modifier paths used by UIPress.
            let input = model.input
            input.handleKey(43, flags: [.command, .shift], down: true)
            input.handleKey(43, flags: [.command, .shift], down: true)
            input.handleKey(43, flags: [], down: false)
            input.handleKey(224, flags: .control, down: true)
            input.handleKey(58, flags: .control, down: true)
            input.releaseLocal()
        }
    }
    func verify(_ model: PhoneModel) {
        if ProcessInfo.processInfo.arguments.contains("--retina") {
            let clean = authority.held == 0 && authority.releaseFailures == 0 &&
                model.input.sticky.isEmpty && !model.input.dragging && !model.input.keyboardOpen
            let log = sink.received
            let copied = log.contains(.key(227, true)) && log.contains(.key(6,true)) && log.contains(.key(227,false))
            let composed = log.contains(.text("near")) && log.contains(.text("view")) &&
                log.contains(.key(40, true)) && log.contains(.key(40, false))
            let noClick = !log.contains(.button(.secondary, true))
            let presses = log.filter { $0 == .key(41, true) }.count
            let releases = log.filter { $0 == .key(41, false) }.count
            let repeatSafe = ProcessInfo.processInfo.arguments.contains("--pan-probe") ||
                (presses >= 2 && presses == releases && log.filter { $0 == .key(59, true) }.count == 1 &&
                 log.filter { $0 == .key(59, false) }.count == 1)
            proof = clean && copied && composed && noClick && repeatSafe ? "Verified keyboard cleanup" :
                "Check clean \(clean), copy \(copied), draft \(composed), no click \(noClick), repeat \(presses)/\(releases)"
            authority.revoke(.stop, terminal: true)
            return
        }
        if precision {
            let log = sink.received
            let keys: [Injection] = [
                .key(225, true), .key(227, true), .key(43, true), .key(43, false), .key(225, false), .key(227, false),
                .key(224, true), .key(58, true), .key(58, false), .key(224, false),
            ]
            let projected = log.contains { event in
                if case .absolute(let p) = event { return abs(p.x - 0.5) < 0.03 && abs(p.y - 0.5) < 0.03 }
                return false
            }
            let moved = log.contains { if case .move = $0 { return true }; return false }
            let safe = authority.held == 0 && authority.releaseFailures == 0 &&
                !model.input.dragging && model.input.sticky.isEmpty
            proof = selected == 2 && log.starts(with: keys) && projected && moved &&
                log.contains(.button(.secondary, true)) && log.contains(.button(.primary, false)) && safe
                ? "Verified precision" : "Check selection \(selected), keys \(log.starts(with: keys)), " +
                    "projection \(projected), move \(moved), right \(log.contains(.button(.secondary, true))), clean \(safe)"
            authority.revoke(.stop, terminal: true)
            return
        }
        let expected: [Injection] = [
            .key(224, true), .key(6, true), .key(6, false), .key(224, false),
            .key(40, true), .key(40, false), .text("pwd"),
            .key(82, true), .key(82, false), .key(227, true), .key(227, false),
        ]
        proof =
            (sink.received == expected || (ProcessInfo.processInfo.arguments.contains("--editor-audit")
                && sink.received.isEmpty)) && authority.held == 0 && authority.releaseFailures == 0
                && model.input.sticky.isEmpty && !model.input.showDev ? "Verified cleanup" : "Unexpected actions"
        authority.revoke(.stop, terminal: true)
    }
}

/// Test target only. Read the actual drawable and remember object identity
/// across toggles. Never infer pixel dimensions from an accessibility frame.
private struct MetalProbe: UIViewRepresentable {
    final class Probe: UIView {
        weak var original: VideoCanvas?
        private weak var originalLayer: CAMetalLayer?
        private var started = false
        private func canvas(in node: UIView) -> VideoCanvas? {
            if let result = node as? VideoCanvas { return result }
            for child in node.subviews {
                if let result = canvas(in: child) { return result }
            }
            return nil
        }
        override var accessibilityValue: String? {
            get {
                guard let window, let screen = window.windowScene?.screen,
                      let view = canvas(in: window),
                      let layer = view.layer.sublayers?.first(where: { $0 is CAMetalLayer }) as? CAMetalLayer,
                      layer.drawableSize.width > 0 && layer.drawableSize.height > 0 else { return "pending" }
                if !started { original = view; originalLayer = layer; started = true }
                guard original === view, originalLayer === layer else { return "rebuilt" }
                let scale = screen.scale
                guard scale > 1, view.contentScaleFactor == scale, layer.contentsScale == scale,
                      layer.maximumDrawableCount == 2 else { return "invalid scale or queue" }
                let size = layer.drawableSize
                guard abs(layer.frame.width * scale - size.width) <= 1,
                      abs(layer.frame.height * scale - size.height) <= 1 else { return "mismatched drawable" }
                guard abs(window.bounds.width * scale - size.width) <= 1,
                      abs(window.bounds.height * scale - size.height) <= 1,
                      view.convert(view.bounds, to: window).equalTo(window.bounds) else {
                    return "partial " + String(describing: size) + " window " + String(describing: window.bounds.size)
                }
                return "Retina \(Int(scale))x \(Int(size.width))x\(Int(size.height))"
            }
            set {}
        }
    }
    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.isAccessibilityElement = true
        probe.accessibilityTraits = .staticText
        probe.accessibilityLabel = "Drawable audit"
        return probe
    }
    func updateUIView(_ view: Probe, context: Context) {}
}

@main struct TouchFixture: App {
    @UIApplicationDelegateAdaptor(PhoneOrientation.self) private var orientation
    @StateObject private var session = TouchSession()
    @StateObject private var model = PhoneModel()
    var body: some Scene {
        WindowGroup {
            Group {
                if !session.proof.isEmpty {
                    Text(session.proof)
                } else if session.loaded {
                    RemoteScreen(
                        model: model, input: model.input, mailbox: session.inbox,
                        trace: session.trace, geometry: session.geometry,
                        selectDisplay: { session.select($0, in: model) },
                        selectQuality: { session.selectQuality($0, in: model) }
                    )
                    .overlay {
                        if !model.interactive && !model.canToggleInput {
                            Button { session.grant(model) } label: {
                                Text("Grant mock input").frame(minHeight: 44)
                            }.buttonStyle(.borderedProminent).tint(NearviewStyle.interactive)
                        }
                    }
                    .background {
                        if ProcessInfo.processInfo.arguments.contains("--retina") {
                            MetalProbe().frame(width: 4, height: 4)
                        }
                        if ProcessInfo.processInfo.arguments.contains("--pan-probe") {
                            PanProbe(model: model, trace: session.trace).frame(width: 4, height: 4)
                        }
                    }
                    .onChange(of: model.interactive) { before, after in
                        if before && !after && !model.canToggleInput { session.verify(model) }
                    }
                } else {
                    ProgressView().task { try? await session.prepare(model) }
                }
            }
        }
    }
}
#endif
