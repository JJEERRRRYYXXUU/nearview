#if os(iOS) && !targetEnvironment(simulator) && !targetEnvironment(macCatalyst)
import ClientCore
import Foundation
import InputCore
import MediaCore
import QuartzCore
import SharedProtocol
import SwiftUI
import TransportCore
import UIKit

/// Only compiled in the separately signed, staged project in Scripts/device.py.
@main struct DeviceProbeApp: App {
    @StateObject private var test = DeviceProbe()
    var body: some Scene {
        WindowGroup {
            PhoneScene(model: test.model, pairing: test.displayPairing)
                .task { await test.run() }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) {
                    _ in
                    test.background()
                }
        }
    }
}

private enum Trial: String {
    case check, measure, endurance, stop, background, gestures
}

private struct Integrity {
    var previous: UInt64 = 0, marker: UInt64 = 0
    var count = 0, invalid = 0, disorder = 0, maxPatch = 0
    mutating func inspect(_ frame: RawFrame) throws -> UInt64? {
        let ids = try Fidelity.readIDs(frame.pixel)
        if frame.id <= previous || ids.event < marker { disorder += 1 }
        if ids.frame != frame.id || ids.bright != (ids.event % 2 == 1) { invalid += 1 }
        previous = frame.id
        marker = ids.event
        count += 1
        maxPatch = max(maxPatch, ids.patchMax)
        guard invalid == 0, disorder == 0, maxPatch <= 16 else { throw Fault.validation }
        return ids.event == 0 ? nil : ids.event
    }
}

@MainActor private final class DeviceProbe: NSObject, ObservableObject {
    let model = PhoneModel()
    let displayPairing = Pairing(.phone, vault: .inMemory())
    private weak var window: UIWindow?
    private var root: URL?
    private var directory: URL!
    private var stream: Receiver?
    private var checkpoint = "start"
    private var rotationError = false, covered = false, reconnected = false
    private var started = false
    private var inspection = Locked(Integrity())
    private var reason = Locked<Fault?>(nil)
    private var clocks = Locked([[Int64]]())
    private var memory = [[UInt64]]()
    private var hz = 0, checks = 0
    private var gestures = false
    private var expected: MediaPreset = .h264Realtime
    private var began: UInt64 = 0

    private func require(_ value: Bool) throws { if !value { throw Fault.validation } }
    private func wait(_ name: String, seconds: UInt64 = 20, until test: () -> Bool) async throws {
        checkpoint = name
        let timeout = Mono.ns + seconds * 1_000_000_000
        while !test() {
            if Mono.ns > timeout { throw Fault.timeout }
            if rotationError { throw Fault.unsupported }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
    private var active: Bool {
        !model.veiled && UIApplication.shared.applicationState == .active
    }
    private func canvas(_ view: UIView) -> VideoCanvas? {
        if let v = view as? VideoCanvas { return v }
        for child in view.subviews { if let v = canvas(child) { return v } }
        return nil
    }
    private func write(_ name: String, _ values: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent(name), options: [.atomic, .completeFileProtection])
    }
    private func checkActive() throws {
        guard let stream, stream.active, model.receiver === stream, active else { throw Fault.closed }
        guard !stream.trace.failed, stream.hardware == true, inspection.snapshot.invalid == 0,
            inspection.snapshot.disorder == 0
        else { throw Fault.hardware }
    }
    private func open(_ kind: Trial, folder: String) async throws {
        guard let root else { throw Fault.state }
        directory = root.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        inspection = Locked(Integrity())
        clocks = Locked([])
        reason = Locked(nil)
        let pair = Pairing(.phone, vault: .inMemory())
        pair.load()
        guard let identity = pair.identity else { throw Fault.hardware }
        let own = directory.appendingPathComponent("viewer")
        let reply = directory.appendingPathComponent("peer")
        let pin = identity.pin.display.filter { !$0.isWhitespace }
        try Data(pin.utf8).write(to: own, options: [.atomic, .completeFileProtection])
        defer {
            try? FileManager.default.removeItem(at: own)
            try? FileManager.default.removeItem(at: reply)
        }
        try await wait("exchange", seconds: 55) {
            guard let data = try? Data(contentsOf: reply) else { return false }
            return data.last == 10
        }
        let fields = try String(contentsOf: reply, encoding: .utf8).split(whereSeparator: { $0.isWhitespace })
        guard fields.count == 3, let port = UInt16(fields[1]), port != 0 else { throw Fault.format }
        let address = String(fields[0])
        guard LAN.route(to: address)?.loopback == false else { throw Fault.transport }
        pair.peerText = String(fields[2])
        pair.pair()
        guard let peer = pair.saved else { throw Fault.unauthorized }
        let trace = try Trace(
            file: directory.appendingPathComponent("phone.jsonl"),
            retain: kind == .check ? 155_000 : 0)
        let input = kind == .measure || kind == .stop
        let rx = try Receiver(
            host: address, port: port, identity: identity, peer: peer, trace: trace,
            offersInput: input,
            frameEvent: { [inspection] frame in
                try inspection.withLock { try $0.inspect(frame) }
            })
        rx.onClock = { [clocks] sample, t in
            clocks.withLock {
                $0.append([Int64(t - trace.origin), Int64(sample.offsetNS.rounded()), Int64(sample.rttNS)])
            }
        }
        self.stream = rx
        try model.prepare(rx)
        let normal = rx.onStop
        rx.onStop = { [reason] why in
            reason.withLock { $0 = why }
            normal?(why)
        }
        began = Mono.ns
        rx.start()
        try await wait("handshake") { rx.active || self.reason.snapshot != nil }
        try require(rx.active)
        try await wait("video") {
            trace.total(.f11) >= 20 && rx.clock != nil || trace.total(.failure) >= 8 || !rx.active
        }
        checkpoint = "hardware"
        try checkActive()
        let expectedSpec = try VideoSpec(preset: expected)
        try require(rx.videoSpec == expectedSpec)
        guard let window, let geometry = model.geometry, let view = canvas(window),
            let layer = view.layer.sublayers?.compactMap({ $0 as? CAMetalLayer }).first
        else { throw Fault.state }
        try checkPixels(window, view, geometry)
        try require(
            geometry.width == 1920 && geometry.height == 1080 && model.interactive == input
                && layer.device != nil
                && trace.total(.f11) > 0 && trace.total(.gpuDone) > 0)
        hz = window.windowScene?.screen.maximumFramesPerSecond ?? 0
        try write("connected", status())
    }
    private func checkPixels(_ window: UIWindow, _ view: VideoCanvas, _ geometry: Geometry) throws {
        let viewport = try model.viewport.resolve(size: view.bounds.size, geometry: geometry)
        guard let scale = window.windowScene?.screen.scale,
            let layout = RetinaLayout(bounds: view.bounds, content: viewport.frame, scale: scale),
            let layer = view.layer.sublayers?.compactMap({ $0 as? CAMetalLayer }).first
        else { throw Fault.hardware }
        // CALayer recomputes frame from position and anchor point. A
        // fractional point may round off at 3x. Keep drawable pixels exact.
        let delta = [layer.frame.minX - layout.frame.minX, layer.frame.minY - layout.frame.minY,
                     layer.frame.maxX - layout.frame.maxX, layer.frame.maxY - layout.frame.maxY]
        let aligned = delta.allSatisfy { abs($0 * scale) < 0.01 }
        try require(view.contentScaleFactor == scale && layer.contentsScale == scale
                    && layer.drawableSize == layout.pixels && aligned
                    && view.convert(view.bounds, to: window) == window.bounds
                    && layout.pixels == CGSize(width: window.bounds.width * scale, height: window.bounds.height * scale))
    }
    private func rotate(_ target: UIInterfaceOrientation, _ mask: UIInterfaceOrientationMask) async throws {
        guard let window, let scene = window.windowScene, let stream else { throw Fault.state }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] _ in self?.rotationError = true }
        try await wait("rotation", seconds: 6) {
            scene.effectiveGeometry.interfaceOrientation == target
                && (window.bounds.width > window.bounds.height) == target.isLandscape
        }
        let count = stream.trace.total(.f11)
        try await wait("rotationDraw") { stream.trace.total(.f11) >= count + 30 }
        try checkActive()
        guard let view = canvas(window), let geometry = model.geometry else { throw Fault.state }
        try checkPixels(window, view, geometry)
        checks += 1
    }
    private func viewport() async throws {
        guard let window, let geometry = model.geometry, let stream else { throw Fault.state }
        try await rotate(.portrait, .portrait)
        guard let view = canvas(window) else { throw Fault.state }
        let size = view.bounds.size
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let drag = CGSize(width: size.width / 8, height: 0)
        try require(model.viewport.mode == .readable)
        model.viewport = ViewportState()
        let fit = try model.viewport.resolve(size: size, geometry: geometry)
        let start = view.convert(fit.frame, to: window)
        let zoomed = try fit.adjusted(factor: 2, focus: center, translation: drag)
        model.viewport.commit(zoomed)
        let n = stream.trace.total(.f11)
        try await wait("pinchPan") { stream.trace.total(.f11) >= n + 18 }
        try checkPixels(window, view, geometry)
        let after = view.convert(zoomed.frame, to: window)
        try require(
            model.viewport.zoom == 2 && model.viewport.pan == drag && abs(after.width - start.width * 2) < 2
                && abs(after.midX - start.midX - drag.width) < 2)
        let focus = try zoomed.content(at: center)
        model.viewport.zoomIn()
        let mapped = try model.viewport.resolve(size: size, geometry: geometry).local(focus)
        try require(hypot(mapped.x - center.x, mapped.y - center.y) < 0.001)
        try await rotate(.landscapeLeft, .landscapeLeft)
        try require(model.viewport.mode == .fit && model.viewport.pan == .zero)
        try await rotate(.landscapeRight, .landscapeRight)
        try await rotate(.portrait, .portrait)
    }
    private func inspectRun() async throws {
        guard let stream else { throw Fault.state }
        try await viewport()
        checkpoint = "cadence"
        let first = inspection.snapshot.previous
        for _ in 0..<176 {
            try await Task.sleep(for: .seconds(1))
            try checkActive()
            let samples = stream.trace.samples
            let done = Set(samples.compactMap { $0.stage == .gpuDone ? $0.frame : nil })
            var previous: UInt64 = 0
            var streak = 0
            for sample in samples where sample.stage == .decoded {
                guard let id = sample.frame, id > first, done.contains(id) else { continue }
                streak = previous + 1 == id ? streak + 1 : 1
                previous = id
                if streak >= 500 { return }
            }
        }
        throw Fault.timeout
    }
    private func measure() async throws {
        guard let stream else { throw Fault.state }
        checkpoint = "markers"
        try await Task.sleep(for: .seconds(1))
        for event in 1...1024 {
            try checkActive()
            try require(model.interactive)
            model.input.toggleDrag()
            try require(stream.trace.total(.i1) == event && model.input.dragging == (event % 2 == 1))
            let deadline = Mono.ns + 3_000_000_000
            while stream.trace.lastPresentedEvent != UInt64(event) {
                guard stream.active, Mono.ns < deadline else { throw Fault.timeout }
                try await Task.sleep(for: .milliseconds(1))
            }
            // Sweep the input phase across the 60 Hz source without overlapping tags.
            try await Task.sleep(for: .milliseconds(3 + (event * 7) % 13))
        }
        try await Task.sleep(for: .milliseconds(250))
    }
    private func endurance() async throws {
        guard let stream else { throw Fault.state }
        checkpoint = "endurance"
        let start = Mono.ns
        repeat {
            try checkActive()
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.stride)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            try require(result == KERN_SUCCESS && info.resident_size > 0)
            memory.append([
                Mono.ns - start, info.resident_size, UInt64(ProcessInfo.processInfo.thermalState.rawValue),
                stream.mailbox.pendingID == nil ? 0 : 1, UInt64(stream.trace.total(.f11)),
            ])
            if Mono.ns - start >= 181_000_000_000 { break }
            try await Task.sleep(for: .seconds(1))
        } while true
    }
    func background() {
        guard checkpoint == "background", let window, let stream else { return }
        let masks = window.subviews.filter { $0.accessibilityLabel == "Nearview locked" }
        guard model.veiled, model.receiver == nil, model.geometry == nil, !model.interactive, !stream.active,
            masks.count == 1, let shield = masks.first, window.subviews.last === shield,
            shield.frame == window.bounds, shield.isOpaque, shield.accessibilityViewIsModal,
            shield.backgroundColor != nil, !shield.isHidden, shield.alpha == 1
        else { return }
        covered = true
        try? write("covered", ["shield": true, "disconnected": true])
    }
    private func status() -> [String: Any] {
        let v = inspection.snapshot
        let trace = stream?.trace
        return [
            "decoded": trace?.total(.decoded) ?? 0, "submitted": trace?.total(.f10) ?? 0,
            "gpu": trace?.total(.gpuDone) ?? 0, "presented": trace?.total(.f11) ?? 0,
            "failures": trace?.total(.failure) ?? 0, "markers": trace?.total(.i1) ?? 0,
            "verified": v.count, "invalid": v.invalid, "orderErrors": v.disorder, "patchMax": v.maxPatch,
            "hardware": stream?.hardware.map { $0 ? 1 : 0 } ?? -1, "ceiling": hz,
            "stop": reason.snapshot?.rawValue ?? "none", "rotations": checks, "covered": covered,
            "reconnected": reconnected, "active": active, "received": trace?.total(.f7) ?? 0,
            "mailboxDrops": stream?.mailbox.dropped ?? 0, "thermal": ProcessInfo.processInfo.thermalState.rawValue,
        ]
    }
    private func finish() async throws {
        guard let stream, let window else { throw Fault.state }
        try await wait("clearing") {
            self.model.receiver == nil && self.model.geometry == nil && !stream.active && self.canvas(window) == nil
        }
        let pending = stream.trace.total(.f11)
        try await Task.sleep(for: .milliseconds(450))
        try require(
            active && model.viewport == ViewportState() && !model.interactive && !model.input.dragging
                && stream.mailbox.pop() == nil && canvas(window) == nil && stream.trace.total(.f11) <= pending + 3
                && !window.subviews.contains { $0.accessibilityLabel == "Nearview locked" })
        let trace = stream.trace
        try await Task.detached { try trace.flush() }.value
        let v = inspection.snapshot
        let rtts = clocks.snapshot.map { $0[2] }.sorted()
        try require(
            !rtts.isEmpty && v.count == trace.total(.decoded) && v.invalid == 0 && v.disorder == 0 && v.maxPatch <= 16
                && stream.hardware == true)
        let elapsed = (Mono.ns - began) / 1_000_000
        let report = """
            # Nearview Session Report
            - iOS \(ProcessInfo.processInfo.operatingSystemVersion.majorVersion) · \(expected.hevc ? "HEVC" : "H.264") · 1920 × 1080 · 60 fps
            - Hardware decode confirmed · Metal · platform synchronization
            - Elapsed ms \(elapsed) · RTT median µs \(rtts[(rtts.count - 1)/2] / 1000)
            - Decoded \(v.count) · GPU completed \(trace.total(.gpuDone)) · presented \(trace.total(.f11))
            - Mailbox replacements \(stream.mailbox.dropped) · thermal state \(ProcessInfo.processInfo.thermalState.rawValue)
            - Invalid IDs \(v.invalid) · order errors \(v.disorder) · maximum patch error \(v.maxPatch)
            - Cleared and disconnected · \(reason.snapshot?.rawValue ?? "none")
            """
        try Data((report + "\n").utf8).write(to: directory.appendingPathComponent("report.md"), options: .atomic)
        var stats = status()
        stats["origin"] = trace.origin
        stats["clocks"] = clocks.snapshot
        stats["memory"] = memory
        stats["cleared"] = true
        if gestures { stats["gestures"] = true }
        try write("phone.json", stats)
    }
    func run() async {
        guard !started else { return }
        started = true
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 4, args[0] == "nearview-check", let id = UUID(uuidString: args[1]),
            let trial = Trial(rawValue: args[2]), let codec = MediaPreset(rawValue: args[3]),
            !codec.lowLatency, Bundle.main.bundleIdentifier?.hasSuffix(".checks") == true
        else { return }
        expected = codec
        let previous = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = previous }
        do {
            var location = try FileManager.default.url(
                for: .documentDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            .appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: location, withIntermediateDirectories: false)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try location.setResourceValues(flags)
            root = location
            directory = location
            try await wait("foreground") {
                self.window =
                    UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
                return self.window != nil && self.active && self.model.rendererReady
            }
            UIApplication.shared.isIdleTimerDisabled = true
            try require(model.path == .metal)
            if trial == .stop {
                try await open(.check, folder: "first")
                model.disconnect()
                try await finish()
                reconnected = true
            }
            try await open(trial, folder: "trial")
            switch trial {
            case .check: try await inspectRun()
            case .measure: try await measure()
            case .endurance: try await endurance()
            case .gestures:
                // The XCTest runner drives the actual SwiftUI magnify and drag
                // recognizers. This entry point only observes their effects.
                guard let window, let view = canvas(window), let geometry = model.geometry else { throw Fault.state }
                func content() throws -> CGRect {
                    try checkPixels(window, view, geometry)
                    let state = try model.viewport.resolve(size: view.bounds.size, geometry: geometry)
                    return view.convert(state.frame, to: window)
                }
                let initial = try content()
                let fit = try Viewport(size: view.bounds.size, geometry: geometry)
                try require(model.viewport.mode == .readable)
                try await wait("magnify") { self.model.viewport.zoom > 2.5 }
                let pan = model.viewport.pan
                try await wait("drag") { abs(self.model.viewport.pan.width - pan.width) > 25 }
                try await Task.sleep(for: .milliseconds(120))
                let moved = try content()
                try require(moved.width > initial.width * 1.2 && abs(moved.midX - initial.midX) > 20)
                try await wait("fit") { self.model.viewport == ViewportState() }
                try await Task.sleep(for: .milliseconds(150))
                let reset = try content()
                try require(abs(reset.width - fit.frame.width) < 2 && abs(reset.midX - initial.midX) < 2)
                gestures = true
            case .stop:
                model.input.toggleDrag()
                try require(model.input.dragging)
                try await wait("abrupt") { self.model.receiver == nil }
                try require(reason.snapshot != nil)
            case .background:
                try write("ready", status())
                try await wait("background", seconds: 50) { self.covered }
                try await wait("resume") { self.active }
            }
            if trial != .stop && trial != .background {
                try checkActive()
                model.disconnect()
            }
            try await finish()
        } catch {
            if directory != nil {
                var data = status()
                data["at"] = checkpoint
                data["reason"] = (error as? Fault)?.rawValue ?? "test"
                try? write("failed", data)
            }
            model.disconnect()
        }
    }
}
#endif
