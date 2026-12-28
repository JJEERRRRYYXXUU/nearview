#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import Foundation
import InputCore
import MediaCore
import QuartzCore
import SharedProtocol
import SwiftUI
import TransportCore
import UIKit

/// Only the isolated Simulator project in Scripts/simulator.py uses this entry
/// point. The regular app never sees test arguments, pins or a loopback host.
@main struct SimulatorProbeApp: App {
    @StateObject private var test = SimulatorProbe()
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: test.model, pairing: test.pairing)
                .task { await test.run() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) {
                    _ in
                    test.didEnterBackground()
                }
        }
    }
}

@MainActor private final class SimulatorProbe: ObservableObject {
    let model = PhoneModel()
    let pairing = Pairing(.phone, vault: .inMemory())
    private let folder = FileManager.default.temporaryDirectory
    private var started = false
    private var checkpoint = "launch"
    private var stream: Receiver?
    private weak var window: UIWindow?
    private var backgrounded = false
    private var orientationFailed = false
    private var lastVisibleID: UInt64 = 0
    private var matchedScreens = 0
    private let stopped = Locked<Fault?>(nil)
    private let checked = Locked((last: UInt64(0), count: 0, errors: 0))
    private var trace: Trace? { stream?.trace }
    private func url(_ name: String) -> URL { folder.appendingPathComponent("nv-" + name) }
    private func write(_ key: String, _ fields: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: fields).write(to: url(key), options: .atomic)
    }
    private func wait(_ name: String, _ test: () -> Bool) async throws {
        checkpoint = name
        for _ in 0..<500 {
            if test() { return }
            if orientationFailed { throw Fault.unsupported }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw Fault.timeout
    }
    private func canvas(in view: UIView) -> VideoCanvas? {
        if let canvas = view as? VideoCanvas { return canvas }
        for child in view.subviews {
            if let match = canvas(in: child) { return match }
        }
        return nil
    }
    private func require(_ success: Bool) throws {
        guard success else { throw Fault.validation }
    }
    private func frameStats() -> [String: Any] {
        // Read downstream first so concurrent progress cannot make a downstream
        // count exceed an upstream sample from before the same frame arrived.
        let gpu = trace?.total(.gpuDone) ?? 0
        let submitted = trace?.total(.f10) ?? 0
        let verified = checked.snapshot
        return [
            "decoded": trace?.total(.decoded) ?? 0, "submitted": submitted,
            "gpu": gpu, "presented": trace?.total(.f11) ?? 0,
            "failures": trace?.total(.failure) ?? 0, "verified": verified.count,
            "invalid": verified.errors, "hwDecode": stream?.hardware.map { $0 ? "yes" : "no" } ?? "unknown",
        ]
    }
    private func capture(_ name: String) async throws {
        guard let stream, let window else { throw Fault.state }
        let start = stream.trace.total(.f10)
        try await wait(name) { stream.trace.total(.gpuDone) >= start + 15 }
        guard let view = canvas(in: window),
            let layer = view.layer.sublayers?.compactMap({ $0 as? CAMetalLayer }).first
        else { throw Fault.hardware }
        try require(
            model.receiver === stream && stream.active && !model.veiled && !model.interactive && stream.clock != nil
                && layer.device != nil && layer.drawableSize == CGSize(width: 1920, height: 1080)
                && stream.trace.total(.failure) == 0 && checked.snapshot.errors == 0)
        var data = frameStats()
        data["appearance"] = window.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        let frame = view.convert(view.bounds, to: window)
        data["frame"] = [frame.minX, frame.minY, frame.width, frame.height]
        data["window"] = [window.bounds.width, window.bounds.height]
        data["zoom"] = model.viewport.zoom
        data["pan"] = [model.viewport.pan.width, model.viewport.pan.height]
        try write(name, data)
        let ack = url("ack-" + name)
        try await wait("ack-" + name) { FileManager.default.fileExists(atPath: ack.path) }
        let raw = try String(contentsOf: ack, encoding: .utf8)
        guard let visible = UInt64(raw) else { throw Fault.format }
        if model.viewport.zoom == 1 {
            // Match the ID read *outside* the app in a real simctl screenshot.
            let steps = Set(stream.trace.samples.filter { $0.frame == visible }.map(\.stage))
            try require(visible > lastVisibleID && steps.isSuperset(of: [.f7, .f9, .decoded, .f10, .gpuDone]))
            lastVisibleID = visible
            matchedScreens += 1
        } else {
            try require(visible == 0)
        }
    }
    private func rotate(_ target: UIInterfaceOrientation, mask: UIInterfaceOrientationMask) async throws {
        guard let window, let scene = window.windowScene else { throw Fault.state }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] _ in
            self?.orientationFailed = true
        }
        try await wait("rotation") {
            scene.effectiveGeometry.interfaceOrientation == target
                && (window.bounds.width > window.bounds.height) == target.isLandscape
        }
        try await Task.sleep(for: .milliseconds(500))
    }
    private func verifyViewport() async throws {
        guard let window, let view = canvas(in: window), let geometry = model.geometry else { throw Fault.state }
        let size = view.bounds.size
        let fit = try model.viewport.resolve(size: size, geometry: geometry)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let drag = CGSize(width: size.width / 8, height: 0)
        let moved = try fit.adjusted(factor: 2, focus: center, translation: drag)
        model.viewport.commit(moved)
        try require(model.viewport.pan == drag && model.viewport.zoom == 2)
        try await capture("panned")
        let focus = try moved.content(at: center)
        model.viewport.zoomIn()
        let next = try model.viewport.resolve(size: size, geometry: geometry)
        let mapped = try next.local(focus)
        try require(hypot(mapped.x - center.x, mapped.y - center.y) < 0.001)
        try await capture("zoomed")
    }
    func didEnterBackground() {
        guard checkpoint == "background", let window, let stream else { return }
        guard model.veiled, model.receiver == nil, model.geometry == nil, !model.interactive, !stream.active,
            window.subviews.filter({ $0.accessibilityLabel == "Nearview locked" }).count == 1,
            let shield = window.subviews.last, shield.accessibilityLabel == "Nearview locked",
            shield.frame == window.bounds, shield.isOpaque, shield.accessibilityViewIsModal,
            shield.backgroundColor != nil, !shield.isHidden, shield.alpha == 1
        else {
            try? write("failed", ["at": "background-cover"])
            return
        }
        backgrounded = true
        try? write("background", ["covered": true, "disconnected": true])
    }
    func run() async {
        guard !started else { return }
        started = true
        do {
            try await exercise()
        } catch {
            var report = frameStats()
            report["at"] = checkpoint
            report["reason"] = (error as? Fault)?.rawValue ?? "test"
            report["viewer"] = model.receiver != nil
            report["cutoff"] = stopped.snapshot?.rawValue ?? "none"
            report["received"] = trace?.total(.f7) ?? 0
            try? write("failed", report)
            model.disconnect()
        }
    }
    private func exercise() async throws {
        try await wait("foreground") {
            window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            return window != nil && !model.veiled && UIApplication.shared.applicationState == .active
        }
        guard let window else { throw Fault.state }
        // The real Connect button is disabled until the selected renderer
        // is ready. Measure this wait separately from the live pipeline.
        checkpoint = "Metal setup"
        let setup = Mono.ns
        var tick = setup
        var setupGap: UInt64 = 0
        while !model.rendererReady {
            try await Task.sleep(for: .milliseconds(8))
            let now = Mono.ns
            setupGap = max(setupGap, now - tick)
            tick = now
            guard model.metalState != .failed, now - setup < 15_000_000_000 else { throw Fault.hardware }
        }
        try require(model.metalState == .ready && model.path == .metal)
        let setupWait = Mono.ns - setup
        try await rotate(.portrait, mask: .portrait)
        // Keep the visible setup view unpaired so no certificate label appears in screenshots.
        let pairing = Pairing(.phone, vault: .inMemory())
        pairing.load()
        guard let identity = pairing.identity else { throw Fault.hardware }
        try Data(identity.pin.display.filter { !$0.isWhitespace }.utf8).write(to: url("viewer"), options: .atomic)
        try await wait("host") { FileManager.default.fileExists(atPath: url("host").path) }
        let fields = try String(contentsOf: url("host"), encoding: .utf8).split(separator: " ")
        try FileManager.default.removeItem(at: url("host"))
        guard fields.count == 2, let port = UInt16(fields[0]) else { throw Fault.format }
        pairing.peerText = String(fields[1])
        pairing.pair()
        guard let peer = pairing.saved else { throw Fault.unauthorized }
        // Exercise the actual address guard before injecting the isolated test receiver.
        model.address = LAN.loopbackOnly.address
        model.connect(pairing)
        try require(model.receiver == nil && !model.message.isEmpty)
        model.address = ""
        model.message = ""
        let trace = try Trace(retain: 120_000)
        let stream = try Receiver(
            host: LAN.loopbackOnly.address, port: port, identity: identity, peer: peer, trace: trace)
        self.stream = stream
        stream.onFrame = { [checked] frame in
            let marker = try? Fidelity.readIDs(frame.pixel)
            checked.withLock { result in
                if marker?.frame != frame.id || frame.id <= result.last || marker?.event != 0 {
                    result.errors += 1
                }
                result.last = frame.id
                result.count += 1
            }
        }
        try model.prepare(stream)
        let finish = stream.onStop
        stream.onStop = { [stopped] reason in
            stopped.withLock { $0 = reason }
            finish?(reason)
        }
        checkpoint = "first GPU completion"
        let start = Mono.ns
        var previous = start
        var longestGap: UInt64 = 0
        stream.start()
        // Sample main-actor responsiveness through first draw. This interval
        // includes OS scheduling and should never be treated as display time.
        while trace.total(.gpuDone) == 0 {
            try await Task.sleep(for: .milliseconds(8))
            let now = Mono.ns
            longestGap = max(longestGap, now - previous)
            previous = now
            guard model.receiver === stream, now - start < 15_000_000_000 else { throw Fault.timeout }
        }
        let early = trace.samples
        guard let first = early.first(where: { $0.stage == .decoded }),
            let visible = early.first(where: { $0.stage == .visible }),
            let submit = early.first(where: { $0.stage == .f10 }),
            let firstID = submit.frame, submit.ns >= first.ns, submit.ns >= visible.ns
        else { throw Fault.validation }
        let startup: [String: UInt64] = [
            "setupWaitUS": setupWait / 1000, "maxSetupGapUS": setupGap / 1000,
            "firstSubmittedID": firstID,
            "firstDecodeToSubmitUS": (submit.ns - first.ns) / 1000,
            "visibleToSubmitUS": (submit.ns - visible.ns) / 1000,
            "maxMainGapUS": longestGap / 1000,
        ]
        try await wait("decode") { checked.snapshot.count >= 120 || model.receiver == nil }
        try require(model.receiver === stream && checked.snapshot.count >= 120)
        try await capture("portrait")
        try await verifyViewport()
        try await rotate(.landscapeLeft, mask: .landscapeLeft)
        try require(model.viewport.zoom == 3 && model.viewport.pan == .zero)
        model.viewport = ViewportState()
        try await capture("left")
        try await rotate(.landscapeRight, mask: .landscapeRight)
        try await capture("right")
        try await rotate(.portrait, mask: .portrait)
        try await capture("restored")
        checkpoint = "background"
        try write("ready", frameStats())
        try await wait("background") { backgrounded }
        try await wait("resume") {
            !model.veiled && UIApplication.shared.applicationState == .active && canvas(in: window) == nil
        }
        try await Task.sleep(for: .milliseconds(450))
        try require(
            model.receiver == nil && model.geometry == nil && !model.interactive && !stream.active
                && model.viewport == ViewportState() && stream.mailbox.pop() == nil
                && !window.subviews.contains { $0.accessibilityLabel == "Nearview locked" })
        let samples = trace.samples
        func ids(_ stage: Stage) -> Set<UInt64> { Set(samples.filter { $0.stage == stage }.compactMap(\.frame)) }
        let sent = ids(.f10)
        try require(
            sent.count >= 120 && sent.isSubset(of: ids(.decoded)) && ids(.gpuDone).isSubset(of: sent)
                && trace.total(.f11) == 0 && trace.total(.failure) == 0 && checked.snapshot.errors == 0
                && checked.snapshot.count == trace.total(.decoded))
        try require(matchedScreens == 4)
        var final = frameStats()
        final["startup"] = startup
        final["matchedScreens"] = matchedScreens
        final["cleared"] = true
        try write("passed", final)
    }
}
#endif
