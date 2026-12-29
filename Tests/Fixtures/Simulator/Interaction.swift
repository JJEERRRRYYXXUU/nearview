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
        loaded = true
    }
    func grant(_ model: PhoneModel) {
        sender.setGeometry(12)
        try! sender.receive(authority.enableLocally(now: time, permitted: true))
        model.input.use(sender)
        model.interactive = true
        model.info = "Mock input"
    }
    func verify(_ model: PhoneModel) {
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

@main struct TouchFixture: App {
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
                        trace: session.trace, geometry: session.geometry
                    )
                    .overlay {
                        if !model.interactive {
                            Button("Grant mock input") { session.grant(model) }.buttonStyle(.borderedProminent)
                        }
                    }
                    .onChange(of: model.interactive) { before, after in
                        if before && !after { session.verify(model) }
                    }
                } else {
                    ProgressView().task { try? await session.prepare(model) }
                }
            }
        }
    }
}
#endif
