#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import InputCore
import QuartzCore
import SharedProtocol
import SwiftUI
import UIKit

/// Only the disposable Simulator touch fixture creates this observer. A
/// second display link measures main-thread callback intervals, not scanout.
struct PanProbe: UIViewRepresentable {
    let model: PhoneModel
    let trace: Trace

    final class Probe: UIView {
        private enum Phase { case warmup, idle, opening, restoring, rest, trackpad }
        private var phase = Phase.warmup
        private var clock: CADisplayLink?
        private weak var input: PhoneInput?
        private weak var canvas: VideoCanvas?
        private weak var metal: CAMetalLayer?
        private let trace: Trace
        private var base: Viewport?
        private var report = "pending"
        private var warmed = false
        private var since = 0.0
        private var last = 0.0
        private var idle: [Double] = []
        private var moving: [Double] = []
        private var openingMS: [Double] = []
        private var closingMS: [Double] = []
        private var reopenMS: Double?
        private var immediate = 0
        private var transitions: [Double] = []
        private var drags: [Double] = []
        private var previous = CGSize.zero
        private var restored = 0
        private var interrupted = false
        private var idleCPU: UInt64 = 0
        private var motionCPU: UInt64 = 0
        private var motionStart = 0.0
        private var reduced: Bool { UIAccessibility.isReduceMotionEnabled }

        init(model: PhoneModel, trace: Trace) {
            input = model.input
            self.trace = trace
            super.init(frame: .zero)
            isAccessibilityElement = true
            accessibilityTraits = .staticText
            accessibilityLabel = "Pan audit"
        }
        required init?(coder: NSCoder) { nil }

        override var accessibilityValue: String? {
            get {
                guard let pad = input?.pad else { return "pending pad" }
                let pan = pad.viewport.pan
                let state = String(format: " x=%.2f y=%.2f zoom=%.2f", pan.width, pan.height, pad.viewport.zoom)
                let marker =
                    pad.layer.sublayers?.contains {
                        $0 is CAShapeLayer && !$0.isHidden && $0.opacity > 0 && pad.bounds.intersects($0.frame)
                    } ?? false
                return report + state + " marker=\(marker)" + " focus=" + (pad.isFirstResponder ? "pad" : "other")
            }
            set {}
        }

        private func findCanvas(_ node: UIView) -> VideoCanvas? {
            if let view = node as? VideoCanvas { return view }
            for child in node.subviews {
                if let view = findCanvas(child) { return view }
            }
            return nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            if window != nil && report == "pending" {
                let clock = CADisplayLink(target: self, selector: #selector(sample))
                clock.add(to: .main, forMode: .common)
                self.clock = clock
            }
        }
        func stop() {
            clock?.invalidate()
            clock = nil
        }
        private func fail(_ reason: String) {
            report = "fail " + reason
            stop()
            input?.pad?.dismissKeyboard()
        }

        // Samples, p50, p95, worst (ms), intervals above 1.5x idle p50.
        private func stats(_ values: [Double]) -> String {
            let baseline = idle.sorted()[idle.count / 2]
            guard !values.isEmpty else { return "none" }
            let v = values.sorted()
            let slow = v.filter { $0 > baseline * 1.5 }.count
            return String(
                format: "%d/%.2f/%.2f/%.2f/%d", v.count, v[v.count / 2],
                v[Int(ceil(Double(v.count) * 0.95)) - 1], v.last!, slow)
        }

        private func summary() -> String {
            // Whole process CPU, one core = 100%. Motion includes keyboard work and settles.
            let cpu = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
            let motionTime = CACurrentMediaTime() - motionStart
            let idlePct = Double(motionCPU - idleCPU) / (idle.reduce(0, +) * 1e4)
            let motionPct = Double(cpu - motionCPU) / (motionTime * 1e7)
            let load = String(format: " CPU=%.1f/%.1f%%", idlePct, motionPct)
            let operations = String(format: " openMax=%.2f closeMax=%.2f",
                                    openingMS.max() ?? 0, closingMS.max() ?? 0)
                + " immediate=\(immediate)/\(openingMS.count)"
                + (reopenMS.map { String(format: " interruptedOpen=%.2f", $0) } ?? "")
            return "pass reduced=\(reduced) idle=\(stats(idle)) pan=\(stats(moving))"
                + load + operations + " transition=" + stats(transitions)
        }

        // Compare UIKit hit testing with the pixel-snapped Metal crop at two
        // opposite corners, including while the keyboard is still travelling.
        private func cornersMatch(_ view: Viewport, density: CGFloat) -> Bool {
            let bounds = CGRect(origin: .zero, size: view.size)
            guard let layout = RetinaLayout(bounds: bounds, content: view.frame, scale: density) else { return false }
            let source = layout.source
            let dest = layout.destination
            let corners = [CGPoint(x: dest.minX + 2, y: dest.minY + 2), CGPoint(x: dest.maxX - 2, y: dest.maxY - 2)]
            return corners.allSatisfy { pixel in
                let hit = CGPoint(x: pixel.x / density, y: pixel.y / density)
                guard let unit = try? view.content(at: hit) else { return false }
                let x = dest.minX + (unit.x - source.minX) * dest.width / source.width
                let y = dest.minY + (unit.y - source.minY) * dest.height / source.height
                return abs(pixel.x - x) < 1 && abs(pixel.y - y) < 1
            }
        }

        private func activeDock() -> TypingDock? {
            guard let pad = input?.pad, pad.input.keyboardOpen, !pad.isFirstResponder else { return nil }
            return pad.subviews.compactMap { $0 as? TypingDock }.first { dock in
                dock.subviews.contains { $0 is UITextView && $0.isFirstResponder }
            }
        }

        private func open(at now: Double, interrupting: Bool = false) {
            phase = .opening
            since = now
            let started = CACurrentMediaTime()
            input?.openKeyboard()
            let elapsed = (CACurrentMediaTime() - started) * 1000
            openingMS.append(elapsed)
            if interrupting { reopenMS = elapsed }
            if activeDock() != nil { immediate += 1 }
        }

        @objc private func sample() {
            guard let window, let pad = input?.pad, pad.mode == .trackpad,
                let cursor = input?.currentCursor, let screen = window.windowScene?.screen
            else { return }
            let now = CACurrentMediaTime()
            let current = pad.viewport
            let pan = current.pan
            let density = screen.scale
            if phase == .warmup && pad.input.keyboardOpen {
                warmed = true
                since = now
                return
            }
            guard let base else {
                guard pad.isFirstResponder, pan == .zero, let canvas = findCanvas(window),
                    let layer = canvas.layer.sublayers?.first(where: { $0 is CAMetalLayer }) as? CAMetalLayer,
                    trace.total(.f10) > 0
                else { return }
                self.canvas = canvas
                metal = layer
                self.base = current
                previous = pan
                since = now
                return
            }
            guard let canvas, let metal, canvas.window === window, metal.superlayer === canvas.layer,
                canvas.convert(canvas.bounds, to: window) == window.bounds,
                metal.contentsScale == density, metal.frame == canvas.bounds,
                metal.drawableSize
                    == CGSize(width: window.bounds.width * density, height: window.bounds.height * density),
                current.size == base.size, current.zoom == base.zoom, trace.total(.failure) == 0
            else {
                return fail("canvas changed")
            }
            let elapsed = (now - last) * 1000
            last = now
            defer { previous = pan }
            if phase == .opening || phase == .restoring {
                // Include native responder delays before the first moving frame.
                transitions.append(elapsed)
                if pan != previous { moving.append(elapsed) }
            }
            switch phase {
            case .warmup:
                guard warmed, now - since > 0.55, pan == base.pan, pad.isFirstResponder else { return }
                idleCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                phase = .idle
            case .idle:
                guard pan == base.pan && pad.isFirstResponder else { return fail("idle drift or focus") }
                idle.append(elapsed)
                if idle.count == 60 {
                    motionCPU = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
                    motionStart = now
                    open(at: now)
                }
            case .opening:
                guard now - since < 8 else { return fail("keyboard did not settle") }
                // A coalesced close can retain the editor. A surviving dock
                // alone is not evidence that text input has regained focus.
                guard let dock = activeDock() else { return fail("missing keyboard focus") }
                guard let focus = try? ContentPoint(x: cursor.x, y: cursor.y, generation: base.geometry.generation),
                    dock.frame.minY > 0, dock.frame.minY < base.size.height * 0.8,
                    let target = try? base.avoidingKeyboard(
                        insetPixels: (base.size.height - dock.frame.minY) * density, density: density, focus: focus)
                else { return }
                let partial = pan != base.pan && pan != target.pan
                let atTarget = target.pan == pan && pan != base.pan
                if (restored == 0 && !reduced && partial) || atTarget {
                    if restored == 0 && !reduced && !partial { return fail("no opening midpoint") }
                    guard cornersMatch(current, density: density) else { return fail("misaligned touch projection") }
                    since = now
                    phase = .restoring
                    let started = CACurrentMediaTime()
                    pad.dismissKeyboard()
                    closingMS.append((CACurrentMediaTime() - started) * 1000)
                    guard !pad.input.keyboardOpen else { return fail("dismiss retained input") }
                }
            case .restoring:
                guard abs(pan.height - base.pan.height) <= abs(previous.height - base.pan.height) + 0.01 else {
                    return fail("moved away during keyboard return")
                }
                if reduced && pan != previous && pan != base.pan { return fail("animated reduced return") }
                // XCTest waits for UI quiescence. Trigger the second keyboard
                // before the first restoration completes on the real display link.
                if restored == 1 && !interrupted && !reduced && pan != base.pan && pan != previous {
                    interrupted = true
                    open(at: now, interrupting: true)
                    return
                }
                guard pan == base.pan, pad.isFirstResponder else {
                    if now - since > 2 { fail("restore \(restored)") }
                    return
                }
                restored += 1
                since = now
                phase = .rest
            case .rest:
                guard pan == base.pan, pad.isFirstResponder else { return fail("drift after dismissal") }
                guard now - since > 0.45 else { return }
                if restored < 3 {
                    open(at: now)
                } else if !reduced && !interrupted {
                    fail("no return midpoint")
                } else {
                    report = summary()
                    phase = .trackpad
                }
            case .trackpad:
                // XCUITest performs the strokes after seeing the restoration
                // result. Exclude keyboard presentation and stationary time.
                if pad.input.keyboardOpen {
                    report += " drag=" + stats(drags)
                    stop()
                } else if pan != previous {
                    drags.append(elapsed)
                }
            }
        }
    }

    func makeUIView(context: Context) -> Probe { Probe(model: model, trace: trace) }
    func updateUIView(_ view: Probe, context: Context) {}
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stop() }
}
#endif
