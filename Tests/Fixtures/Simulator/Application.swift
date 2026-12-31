#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import CoreImage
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
    private let checked = Locked((last: UInt64(0), count: 0, errors: 0, refinements: 0))
    private let tones = Locked(0)
    private let settling = Locked(false)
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
        guard let view = canvas(in: window), let geometry = model.geometry, let scene = window.windowScene,
            let layer = view.layer.sublayers?.compactMap({ $0 as? CAMetalLayer }).first
        else { throw Fault.hardware }
        let viewport = try model.viewport.resolve(size: view.bounds.size, geometry: geometry)
        let scale = scene.screen.scale
        guard let layout = RetinaLayout(bounds: view.bounds, content: viewport.frame, scale: scale) else {
            throw Fault.validation
        }
        // CALayer recomputes frame from position and anchor point. A
        // fractional point may round off at 3x. Keep drawable pixels exact.
        let delta = [layer.frame.minX - layout.frame.minX, layer.frame.minY - layout.frame.minY,
                     layer.frame.maxX - layout.frame.maxX, layer.frame.maxY - layout.frame.maxY]
        let aligned = delta.allSatisfy { abs($0 * scale) < 0.01 }
        checkpoint = "\(name) viewport · \(scale)x · \(layer.drawableSize) expected \(layout.pixels) · aligned \(aligned)"
        try require(
            view.contentScaleFactor == scale && layer.contentsScale == scale && aligned
                && model.receiver === stream && stream.active && !model.veiled && !model.interactive && stream.clock != nil
                && layer.device != nil && layer.drawableSize == layout.pixels
                && view.convert(view.bounds, to: window) == window.bounds
                && layout.pixels == CGSize(width: window.bounds.width * scale, height: window.bounds.height * scale)
                && stream.trace.total(.failure) == 0 && checked.snapshot.errors == 0)
        var data = frameStats()
        data["appearance"] = window.traitCollection.userInterfaceStyle == .dark ? "dark" : "light"
        // Report the full projected desktop, including the clipped portion.
        // The external screenshot probe independently checks its pixel markers.
        let frame = view.convert(viewport.frame, to: window)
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
    private func inspect(_ name: String, _ data: [String: Any]) async throws {
        try await Task.sleep(for: .milliseconds(450))
        try write(name, data)
        try await wait(name) { FileManager.default.fileExists(atPath: url("ack-" + name).path) }
    }
    private func verifyEntry(local: Pairing, pin: Fingerprint) async throws {
        checkpoint = "overlay validation"
        let synthetic = [100, 64, 0, 42].map(String.init).joined(separator: ".")
        let names = [synthetic, "fd12:3456:789a::42", "studio.test" + ".ts.net"]
        let offer = try Invitation.issue(addresses: names, port: QUICLink.port, host: pin)
        guard let qr = PairingQR.image(for: offer), let decoded = PairingQR.read(CIImage(cgImage: qr))
        else { throw Fault.format }
        try require(decoded == offer.compact)
        local.review(decoded + "~")
        try require(!local.busy && !local.notice.isEmpty)
        local.invitationText = decoded
        local.review(local.invitationText)
        try require(local.busy && local.invitationText.isEmpty && local.saved == nil)
        local.cancelInvitation()
        let parsed = try Invitation(decoded)
        for name in parsed.addresses {
            model.setEndpoint(name, parsed.port)
            try require(model.address == name && LAN.validCandidate(model.address))
        }
        try require(!LAN.validCandidate(LAN.loopbackOnly.address))
        try await inspect("overlay", ["candidates": names.count, "qr": true, "invalidRejected": true])
        model.address = ""
    }

    private func companion(_ stream: Receiver) async throws {
        let input = model.input
        try await wait("mock grant") { model.interactive && model.tools.hasAudio }
        try await wait("static refinement") {
            guard let stats = model.tools.statistics() else { return false }
            return stats.idle && stats.idleKbps == 0 && stats.refinements == 1 && stats.decoded >= 100
        }
        guard let stats = model.tools.statistics(), let playback = stream.audio, let window else { throw Fault.missing }
        let start = stream.trace.total(.decoded)
        try await Task.sleep(for: .milliseconds(800))
        try require(start == stream.trace.total(.decoded) && checked.snapshot.refinements == 1)
        try require(stats.encoded >= 100 && tones.snapshot >= 100 && !stats.audioUnavailable && playback.available)
        try require(model.tools.muted && playback.buffer.depthMS == 0 && !model.tools.optedIn)
        model.tools.volume = 0
        model.tools.muted = false
        model.tools.muted = true
        model.tools.volume = 0.5
        input.toggleDev()
        input.toggle(224)
        try require(input.showDev && input.sticky == [224] && !input.managing)
        try await inspect(
            "dev-portrait",
            [
                "portrait": window.bounds.height > window.bounds.width, "ctrlHeld": input.sticky.contains(224),
                "decodedOpus": stats.decoded, "markers": tones.snapshot, "muted": model.tools.muted,
                "idleKbps": stats.idleKbps ?? UInt32.max, "activeKbps": stats.activeKbps ?? 0,
                "refinements": stats.refinements, "repeatedVideo": stream.trace.total(.decoded) - start,
            ])
        input.interrupt()
        input.toggle(224)
        input.tapKey(40)
        try require(input.sticky.isEmpty && input.hint.isEmpty)
        // A local sheet must never pass a physical key, gesture or shortcut
        // on to the host, even when the mock grant remains active.
        func checkLocalFocus() throws {
            let sent = stream.trace.total(.i1)
            input.handleKey(4, flags: .command, down: true)
            input.handleKey(4, flags: [], down: false)
            input.toggle(227)
            input.interrupt()
            input.tapKey(40)
            input.click(secondary: false)
            input.move(CGPoint(x: 4, y: 12), scroll: true)
            try require(input.editingLocally && input.sticky.isEmpty && stream.trace.total(.i1) == sent)
        }
        input.setOptionsVisible(true)
        try checkLocalFocus()
        input.setOptionsVisible(false)
        input.manageMacros()
        try checkLocalFocus()
        let library = input.library
        let original = library.items
        var added = DevMacro(name: "Location", action: .snippet("pwd"))
        try require(library.upsert(added))
        added.name = "Working folder"
        try require(library.upsert(added))
        library.move(IndexSet(integer: original.count), to: 0)
        try require(MacroLibrary().items.first == added)
        try await inspect("macros", ["saved": true, "count": library.items.count])
        input.managing = false
        // Geometry updates are rejected during an in-flight sheet dismissal.
        // Observe UIKit completion instead of assuming a fixed animation time.
        try await wait("macro dismissal") {
            guard let root = window.rootViewController else { return false }
            return root.presentedViewController == nil && root.transitionCoordinator == nil
        }
        input.run(added)
        library.remove(IndexSet(integer: 0))
        try require(MacroLibrary().items == original && input.hint.isEmpty)
        input.toggleDev()
        try require(!input.showDev)
        try await rotate(.landscapeLeft, mask: .landscapeLeft)
        input.toggleDev()
        input.tapKey(82)
        input.toggle(227)
        try require(input.showDev && input.sticky == [227] && input.hint.isEmpty)
        try await inspect(
            "dev-landscape",
            [
                "landscape": window.bounds.width > window.bounds.height, "cmdHeld": input.sticky.contains(227),
                "macroRestored": library.items == original, "viewOnlyBlocked": true,
            ])
    }

    func didEnterBackground() {
        guard checkpoint == "background", let window, let stream else { return }
        guard model.veiled, model.receiver == nil, model.geometry == nil, !model.interactive, !stream.active,
            model.input.sticky.isEmpty, !model.input.showDev, !model.tools.optedIn, stream.audio?.buffer.depthMS == 0,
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
        try await verifyEntry(local: pairing, pin: Fingerprint(String(fields[1])))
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
            host: LAN.loopbackOnly.address, port: port, identity: identity, peer: peer, trace: trace, offersInput: true)
        self.stream = stream
        model.tools.muted = true
        stream.audio?.set(muted: true, volume: 0)
        stream.audio?.onDecoded = { [tones] _, block in
            if block.interleaved.contains(where: { abs($0) > 0.02 }) { tones.withLock { $0 += 1 } }
        }
        stream.onFrame = { [checked, settling] frame in
            let marker = try? Fidelity.readIDs(frame.pixel)
            checked.withLock { result in
                let repeated =
                    settling.snapshot && result.refinements == 0 && marker?.frame == result.last
                    && result.last + 1 == frame.id
                if repeated { result.refinements += 1 }
                if (!repeated && marker?.frame != frame.id) || frame.id <= result.last || marker?.event != 0 {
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
        try require(model.viewport.mode == .readable && model.viewport.zoom == 2)
        // Let the external pixel probe see all four uncropped source markers.
        model.input.collapsed = true
        model.viewport = ViewportState()
        try await capture("portrait")
        try await verifyViewport()
        try await rotate(.landscapeLeft, mask: .landscapeLeft)
        try require(model.viewport.mode == .fit && model.viewport.pan == .zero)
        try await capture("left")
        try await rotate(.landscapeRight, mask: .landscapeRight)
        try await capture("right")
        try await rotate(.portrait, mask: .portrait)
        model.input.toggleDev()
        model.input.interrupt()
        try require(!model.interactive && !model.input.showDev && trace.total(.i1) == 0)
        settling.withLock { $0 = true }
        try require(model.viewport.mode == .readable && model.viewport.zoom == 2)
        model.viewport = ViewportState()
        try await capture("restored")
        model.input.collapsed = false
        try await companion(stream)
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
        try require(model.input.sticky.isEmpty && !model.input.showDev && !model.input.managing)
        var final = frameStats()
        let decodedAudio = trace.total(.audioDecode)
        try require(decodedAudio >= 100 && tones.snapshot >= 100 && tones.snapshot <= decodedAudio)
        try require(trace.total(.audioUnavailable) == 0 && stream.audio?.available == false)
        final["decodedOpus"] = decodedAudio
        final["toneMarkers"] = tones.snapshot
        final["audioDrops"] = trace.features.local().audioDrops
        final["startup"] = startup
        final["matchedScreens"] = matchedScreens
        final["cleared"] = true
        try write("passed", final)
    }
}
#endif
