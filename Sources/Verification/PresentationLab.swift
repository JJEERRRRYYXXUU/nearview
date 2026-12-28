#if os(macOS)
import AppKit
import SharedProtocol
import ClientCore
import Foundation
import QuartzCore
import Metal
import MediaCore

/// Diagnostic only. Ask the display for its maximum refresh cadence without
/// ever waiting for a tick in the submission path. The OS may ignore the hint.
@MainActor private final class RefreshProbe: NSObject {
    private var link: CADisplayLink?
    private var first: CFTimeInterval = 0, last: CFTimeInterval = 0
    private var ticks = 0
    func start(_ view: NSView) {
        let value = view.displayLink(target: self, selector: #selector(beat))
        let hz = PresentationSettings.preferredRate(maximum: view.window?.screen?.maximumFramesPerSecond ?? 60)
        value.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        value.add(to: .main, forMode: .common)
        link = value
    }
    @objc private func beat() {
        guard let link else { return }
        if ticks == 0 { first = link.timestamp }
        last = link.timestamp
        ticks += 1
    }
    func finish() -> Double? {
        link?.invalidate()
        link = nil
        guard ticks > 1, last > first else { return nil }
        return Double(ticks - 1) / (last - first)
    }
}

/// An on-screen synthetic run on the same Mac, without any screen capture, Accessibility or real input.
public enum PresentationLab {
    struct Settings: Codable {
        let encoder: EncoderReadback
        let decoderHardware: Bool?
        let drawableCount, screenCeiling: Int
        let displaySync, withTransaction, paced, onChange, metalLink: Bool
        let events: Int
        let afterFirstFrame: Bool
        let sessionMetrics: Bool?, liveChanges: Int?
        let refreshHz: Double?
        let occlusions, spaceChanges, thermalBegin, thermalEnd: Int
        let lowPower: Bool
    }
    @MainActor public static func run(events: Int, options: Set<String>) throws {
        let afterFirstFrame = options.contains("--after-first-frame")
        let toggleSync = options.contains("--toggle-sync")
        let useMetrics = options.contains("--session-metrics") || toggleSync
        let paced = options.contains("--paced")
        let cover = options.contains("--cover")
        let pressure = options.contains("--pressure")
        let metalLink = options.contains("--metal-link")
        guard !(metalLink && (cover || pressure || paced || options.contains("--refresh"))), !(cover && pressure) else {
            throw Fault.bounds
        }
        guard (5...5000).contains(events), events % 2 == 1 else { throw Fault.bounds }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let name = cover ? "cover" : pressure ? "pressure" : paced ? "paced" : "presentation"
        guard !(useMetrics && metalLink), !toggleSync || events >= 101 else { throw Fault.bounds }
        let trace = try Trace(
            file: URL(fileURLWithPath: ".build/" + name + ".jsonl"), metrics: useMetrics ? SessionMetrics() : nil)
        let lab = try InteractiveLab(trace: trace, options: options)
        let startThermal = ProcessInfo.processInfo.thermalState.rawValue
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 270), styleMask: [.titled, .nonactivatingPanel],
            backing: .buffered, defer: false)
        window.title = "Nearview · Synthetic display check"
        window.level = .floating
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [
            .canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle,
        ]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        guard !(options.contains("--double") && options.contains("--triple")),
            !(options.contains("--sync") && options.contains("--nosync"))
        else { throw Fault.bounds }
        let defaults =
            (paced || pressure || cover || metalLink) ? PresentationSettings() : PresentationSettings.standard
        let settings = PresentationSettings(
            drawables: options.contains("--double") ? .two : options.contains("--triple") ? .three : defaults.drawables,
            synchronized: options.contains("--sync")
                ? true : options.contains("--nosync") ? false : defaults.synchronized)
        let canvas: NSView
        if metalLink {
            canvas = try DisplayLinkControl(mailbox: lab.client.mailbox, trace: trace, settings: settings)
        } else {
            canvas = VideoCanvas(
                mailbox: lab.client.mailbox, path: .metal, trace: trace, paced: paced, settings: settings)
        }
        window.contentView = canvas
        guard let layer = canvas.layer?.sublayers?.compactMap({ $0 as? CAMetalLayer }).first else {
            throw CheckError("Metal surface missing")
        }
        if let rect = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: rect.minX + 24, y: rect.minY + 335))
        }
        let failure = Locked<Error?>(nil)
        let occlusions = Locked(0)
        let spaces = Locked(0)
        let workspace = NSWorkspace.shared.notificationCenter
        let observer = workspace.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { _ in
            spaces.withLock { $0 += 1 }
        }
        defer { workspace.removeObserver(observer) }
        let visibility = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if trace.total(.f10) > 0 && !window.occlusionState.contains(.visible) {
                    occlusions.withLock { $0 += 1 }
                }
            }
        }
        defer { NotificationCenter.default.removeObserver(visibility) }
        let diagnostics = WindowDiagnostics()
        let refresh = RefreshProbe()
        let changes = LiveChanges()
        DispatchQueue.main.async {
            window.orderFrontRegardless()
            CATransaction.flush()
            (canvas as? DisplayLinkControl)?.start()
            if toggleSync, let video = canvas as? VideoCanvas {
                changes.run(video: video, layer: layer, receiver: lab.client)
            }
            if options.contains("--refresh") { refresh.start(canvas) }
            diagnostics.start(window: window, canvas: canvas, trace: trace, pressure: pressure, cover: cover)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try lab.exercise(events: events, drainDisplay: true, afterFirstFrame: afterFirstFrame)
                    Thread.sleep(forTimeInterval: 0.2)
                    try trace.flush()
                } catch { failure.withLock { $0 = error } }
                DispatchQueue.main.async {
                    NotificationCenter.default.removeObserver(visibility)
                    diagnostics.stop()
                    (canvas as? VideoCanvas)?.clear()
                    (canvas as? DisplayLinkControl)?.clear()
                    window.orderOut(nil)
                    app.stop(nil)
                    if let wake = NSEvent.otherEvent(
                        with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                        context: nil, subtype: 0, data1: 0, data2: 0)
                    {
                        app.postEvent(wake, atStart: true)
                    }
                }
            }
        }
        app.run()
        let refreshHz = refresh.finish()
        if let error = failure.snapshot { throw error }
        try trace.flush()
        let actual = Settings(
            encoder: try lab.finalEncoderReadback(), decoderHardware: lab.client.hardware,
            drawableCount: layer.maximumDrawableCount, screenCeiling: NSScreen.main?.maximumFramesPerSecond ?? 0,
            displaySync: layer.displaySyncEnabled, withTransaction: layer.presentsWithTransaction,
            paced: paced, onChange: options.contains("--on-change"), metalLink: metalLink, events: events,
            afterFirstFrame: afterFirstFrame, sessionMetrics: useMetrics ? true : nil,
            liveChanges: toggleSync ? changes.count : nil,
            refreshHz: refreshHz, occlusions: occlusions.snapshot,
            spaceChanges: spaces.snapshot, thermalBegin: startThermal,
            thermalEnd: ProcessInfo.processInfo.thermalState.rawValue,
            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        try JSONEncoder().encode(actual).write(
            to: URL(fileURLWithPath: ".build/" + name + "-settings.json"), options: .atomic)
        try require(
            actual.decoderHardware == true && actual.encoder.realTime == true && actual.encoder.reordering == false
                && actual.drawableCount == settings.drawables.rawValue && actual.displaySync == settings.synchronized
                && !actual.withTransaction, "unexpected real-time or presentation settings")
        if toggleSync {
            try require(changes.count == 2 && changes.verified, "live VSync change interrupted the session")
            print("Two live VSync changes verified on one Metal layer and one authenticated connection")
        }
        if useMetrics, events >= 101, let metrics = trace.metrics {
            let viewer = metrics.snapshot(for: .viewer)
            let owner = metrics.snapshot(for: .host)
            try require(
                viewer.host?.hardware == true && owner.viewer?.hardware == true
                    && viewer.latency(.source) != nil && owner.latency(.rtt) != nil
                    && metrics.localViewer.presented > 0 && metrics.localHost.cleanups > 0,
                "live metrics missing from loopback")
            print("Source, hardware, RTT, presentation and cleanup counters verified")
        }
        if actual.encoder.lowLatencyRequested && actual.encoder.hardwareProperty == nil {
            print("Diagnostic only. The low latency encoder did not provide a direct hardware readback.")
        } else {
            try require(actual.encoder.hardwareProperty == true, "hardware encoder property not confirmed")
        }
        print(
            "Actual window: \(trace.total(.f10)) submissions, \(trace.total(.f11)) presentations, \(trace.total(.failure)) failures"
        )
        if cover || pressure {
            try require(
                diagnostics.verified && (trace.tailAfterPresentationNS ?? .max) < 100_000_000,
                "window intervention or recovery missing")
            if cover { try require(occlusions.snapshot > 0, "no cover signal") }
            return
        }
        try require(
            occlusions.snapshot == 0,
            "AppKit reported the synthetic window was covered. Keep this trace separate from uninterrupted presentation trials."
        )
        try require(
            trace.total(.f11) > 0 && trace.total(.f11) <= trace.total(.f10), "no reported drawable presentation")
        try require(
            (trace.tailAfterPresentationNS ?? UInt64.max) < 100_000_000,
            "decode continued at least 100 ms beyond last presentation")
    }
}
#endif

#if os(macOS)
@MainActor private final class LiveChanges {
    private(set) var count = 0
    private(set) var verified = false

    func run(video: VideoCanvas, layer: CAMetalLayer, receiver: Receiver) {
        let session = receiver.session
        let initial = layer.displaySyncEnabled
        Task { @MainActor in
            var target = 5
            for value in [!initial, initial] {
                while receiver.trace.total(.f11) < target {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                guard receiver.active && receiver.session == session && layer.superlayer === video.layer else { return }
                video.setDisplaySync(value)
                for _ in 0..<100 {
                    if receiver.trace.metrics?.localViewer.display == (value ? .on : .off) { break }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                guard layer.displaySyncEnabled == value else { return }
                count += 1
                target = receiver.trace.total(.f11) + 12
            }
            while receiver.trace.total(.f11) < target && receiver.active {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            verified = receiver.active && receiver.session == session && layer.superlayer === video.layer
        }
    }
}
#endif
