#if os(iOS) && targetEnvironment(simulator)
import ClientCore
import InputCore
import QuartzCore
import SharedProtocol
import SwiftUI
import UIKit

/// XCUITest serializes physical gestures with UI quiescence. Drive the fast
/// reversals on a second display link inside the disposable app, between two
/// real software-key taps from XCTest. Never bypass the first responder, its
/// text delegate, accessory actions or the mock host's input authority.
struct RapidKeyboardProbe: UIViewRepresentable {
    let model: PhoneModel
    let trace: Trace
    let events: () -> [Injection]
    let held: () -> Int

    final class Probe: UIView {
        private enum Phase { case warm, idle, opening, locked, restoring, queued, drained }
        private enum Reopen: Equatable {
            case immediate, nextFrame, nextTurn, midReturn
            case after(Int)
            case finish
        }
        // The first ten reverse within the responder handoff. The second
        // ten require UIKit to actually resign and reacquire the editor.
        private let rapid: [Reopen] = [
            .immediate, .nextFrame, .midReturn, .nextTurn, .immediate,
            .midReturn, .nextFrame, .nextTurn, .midReturn, .finish,
        ]
        private let resigned: [Reopen] = [
            .after(3), .after(4), .after(5), .after(6), .after(7),
            .after(8), .after(3), .after(5), .after(8), .finish,
        ]
        private var plan: [Reopen] { first == nil ? rapid : resigned }
        private var waiting = 0
        private let trace: Trace
        private let events: () -> [Injection]
        private let held: () -> Int
        private weak var input: PhoneInput?
        private weak var canvas: VideoCanvas?
        private weak var metal: CAMetalLayer?
        private weak var activeEditor: UITextView?
        private var clock: CADisplayLink?
        private var phase = Phase.warm
        private var cycle = 0
        private var firstEvent = 0
        private var canvasChecks = 0
        private var last = 0.0
        private var since = 0.0
        private var previousPan = CGSize.zero
        private var warmed = false
        private var idle: [Double] = []
        private var first: Samples?
        private var current = Samples()
        private struct Samples {
            var instant = 0, reversed = 0
            var started = 0, ended = 0
            var willShow: Double?, willHide: Double?
            var show: [Double] = [], hide: [Double] = [], resignation: [Double] = []
            var active: [Double] = []
            var opens: [Double] = [], closes: [Double] = [], ready: [Double] = []
            var didFocus: [Double] = [], geometry: [Double] = []

            // A synchronous responder stall also blocks the next display
            // callback. Time each repeat from request to observed input. The
            // first request after idle is still included in the input stats.
            var slowReopens: Int { ready.dropFirst().filter { $0 > 100 }.count }
        }
        private var settling = 0.0
        private var reduced: Bool { UIAccessibility.isReduceMotionEnabled }
        private var now: Double { CACurrentMediaTime() }

        init(_ fixture: RapidKeyboardProbe) {
            input = fixture.model.input
            trace = fixture.trace
            events = fixture.events
            held = fixture.held
            super.init(frame: .zero)
            isAccessibilityElement = true
            accessibilityLabel = "Rapid keyboard audit"
            accessibilityTraits = .staticText
            accessibilityValue = "pending"
        }
        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil, accessibilityValue == "pending" else { return }
            let clock = CADisplayLink(target: self, selector: #selector(checkFrame))
            self.clock = clock
            for name in [
                UITextView.textDidBeginEditingNotification, UITextView.textDidEndEditingNotification,
                UIResponder.keyboardWillShowNotification, UIResponder.keyboardDidShowNotification,
                UIResponder.keyboardWillHideNotification, UIResponder.keyboardDidHideNotification,
            ] {
                NotificationCenter.default.addObserver(self, selector: #selector(notified(_:)), name: name, object: nil)
            }
            clock.add(to: .main, forMode: .common)
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            clock?.invalidate()
            clock = nil
        }
        @objc private func notified(_ note: Notification) {
            guard phase != .warm && phase != .idle else { return }
            switch note.name {
            case UITextView.textDidBeginEditingNotification:
                current.started += 1
                if phase == .opening { current.didFocus.append((now - since) * 1000) }
            case UITextView.textDidEndEditingNotification:
                current.ended += 1
                if phase == .restoring { current.resignation.append((now - since) * 1000) }
            case UIResponder.keyboardWillShowNotification: current.willShow = now
            case UIResponder.keyboardWillHideNotification: current.willHide = now
            case UIResponder.keyboardDidShowNotification:
                if let willShow = current.willShow { current.show.append((now - willShow) * 1000) }
                current.willShow = nil
            case UIResponder.keyboardDidHideNotification:
                if let willHide = current.willHide { current.hide.append((now - willHide) * 1000) }
                current.willHide = nil
            default: break
            }
        }

        // Durations in ms as n / median / p95 / worst. Keep synchronous
        // calls, delivery, layout and native animation notices distinct.
        private func stats(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "-" }
            let v = values.sorted()
            let p95 = Int(ceil(Double(v.count) * 0.95)) - 1
            let median = (v[(v.count - 1) / 2] + v[v.count / 2]) / 2
            return String(format: "%d/%.2f/%.2f/%.2f", v.count, median, v[p95], v[v.count - 1])
        }

        private func summary(_ batch: Samples) -> String {
            let baseline = idle.isEmpty ? 0 : idle.sorted()[idle.count / 2]
            let late = batch.active.filter { $0 > baseline * 1.5 }.count
            let reopens = Array(batch.ready.dropFirst())
            return "immediate=\(batch.instant) mid=\(batch.reversed) editor=\(batch.started)/\(batch.ended)"
                + " active=\(stats(batch.active)) long=\(late)"
                + " open=\(stats(batch.opens)) begin=\(stats(batch.didFocus)) input=\(stats(batch.ready))"
                + " reinput=\(stats(reopens)) reinputOver100=\(batch.slowReopens)"
                + " layout=\(stats(batch.geometry)) close=\(stats(batch.closes)) resign=\(stats(batch.resignation))"
                + " show=\(stats(batch.show)) hide=\(stats(batch.hide))"
        }

        private func finish(_ result: String) {
            stop()
            let size = metal?.drawableSize ?? .zero
            let total = cycle + (first == nil ? 0 : rapid.count)
            accessibilityValue =
                "\(result) cycles=\(total) reduced=\(reduced) idle=\(stats(idle))"
                + " drawable=\(Int(size.width))x\(Int(size.height)) checks=\(canvasChecks)"
                + " rapid[\(summary(first ?? current))]"
                + (first == nil ? "" : " resigned[\(summary(current))]")
            if result != "pass" { input?.pad?.dismissKeyboard() }
        }

        private func find<T: UIView>(_ type: T.Type, in root: UIView, named label: String? = nil) -> T? {
            if let view = root as? T, label == nil || view.accessibilityLabel == label { return view }
            for child in root.subviews {
                if let view = find(type, in: child, named: label) { return view }
            }
            return nil
        }

        private func open() {
            guard clock != nil, let input, let pad = input.pad else { return }
            guard !input.keyboardOpen, held() == 0 else { return finish("fail dirty reopen") }
            let count = events().count
            guard (cycle == 0 && first == nil) || count == firstEvent + 5 else { return finish("fail late input") }
            firstEvent = count
            phase = .opening
            since = now
            input.openKeyboard()
            current.opens.append((now - since) * 1000)
            if focus(in: pad) { current.instant += 1 }
        }

        private func focus(in pad: ControlPad.PadView) -> Bool {
            guard let editor = find(UITextView.self, in: pad), editor.isFirstResponder,
                editor.markedTextRange == nil, editor.text.isEmpty,
                editor.window != nil, pad.input.keyboardOpen && !pad.isFirstResponder
            else { return false }
            activeEditor = editor
            editor.insertText("x")
            guard events().dropFirst(firstEvent).elementsEqual([.text("x")]), held() == 0 else {
                finish("fail text")
                return false
            }
            current.ready.append((now - since) * 1000)
            return true
        }

        private func lock(_ editor: UITextView, in pad: ControlPad.PadView) {
            guard editor.isFirstResponder && !pad.isFirstResponder else { return finish("fail lost focus") }
            guard let accessory = editor.inputAccessoryView, accessory.window != nil,
                let key = find(UIButton.self, in: accessory, named: "Command"),
                let close = find(UIButton.self, in: accessory, named: "Dismiss keyboard"),
                let dock = find(TypingDock.self, in: pad)
            else { return }
            let top = pad.keyboardLayoutGuide.layoutFrame.minY
            guard top > 0 && top < pad.bounds.height * 0.8 && abs(dock.frame.maxY - top) < 1,
                accessory.bounds.height >= 44 && key.bounds.width >= 43.9 && key.bounds.height >= 43.9,
                close.bounds.width >= 43.9 && close.bounds.height >= 43.9,
                accessory.bounds.contains(close.convert(close.bounds, to: accessory)),
                accessory.bounds.contains(key.convert(key.bounds, to: accessory))
            else { return }
            guard key.accessibilityValue == "Released" && held() == 0 else { return finish("fail dirty modifier") }
            current.geometry.append((now - since) * 1000)
            key.sendActions(for: .primaryActionTriggered)
            key.sendActions(for: .primaryActionTriggered)
            guard key.accessibilityValue == "Locked", held() == 1 else { return finish("fail lock") }
            editor.insertText("c")
            guard
                events().dropFirst(firstEvent).elementsEqual([
                    .text("x"), .key(227, true), .key(6, true), .key(6, false),
                ]),
                held() == 1
            else { return finish("fail chord") }
            phase = .locked
        }

        private func close(in pad: ControlPad.PadView) {
            guard let editor = activeEditor, editor.isFirstResponder, !pad.isFirstResponder,
                let bar = editor.inputAccessoryView,
                let dismiss = find(UIButton.self, in: bar, named: "Dismiss keyboard"),
                held() == 1
            else { return finish("fail stale resign") }
            // Each cycle leaves the modifier locked until the actual dismiss action.
            previousPan = pad.viewport.pan
            since = now
            phase = .restoring
            dismiss.sendActions(for: .primaryActionTriggered)
            current.closes.append((now - since) * 1000)
            guard !pad.input.keyboardOpen, held() == 0, events().count == firstEvent + 5,
                events().last == .key(227, false)
            else { return finish("fail release") }
            activeEditor = nil
            cycle += 1
            switch plan[cycle - 1] {
            case .immediate: open()
            case .nextTurn:
                phase = .queued
                DispatchQueue.main.async { [weak self] in self?.open() }
            default: break
            }
        }

        @objc private func checkFrame() {
            guard let window, let pad = input?.pad, let screen = window.windowScene?.screen else { return }
            let tick = now
            let gap = (tick - last) * 1000
            last = tick
            if phase == .warm {
                if pad.input.keyboardOpen {
                    warmed = true
                    since = tick
                    return
                }
                guard warmed, pad.isFirstResponder, pad.viewport.pan == .zero, tick - since > 0.5,
                    let view = find(VideoCanvas.self, in: window),
                    let layer = view.layer.sublayers?.first(where: { $0 is CAMetalLayer }) as? CAMetalLayer
                else { return }
                guard events().last == .text("c") && held() == 0 else { return finish("fail initial key") }
                canvas = view
                metal = layer
                phase = .idle
                return
            }
            guard let canvas, let metal, canvas.window === window, metal.superlayer === canvas.layer,
                canvas.convert(canvas.bounds, to: window) == window.bounds, metal.contentsScale == screen.scale,
                metal.frame == canvas.bounds,
                metal.drawableSize
                    == CGSize(width: window.bounds.width * screen.scale, height: window.bounds.height * screen.scale),
                trace.total(.f10) > 0 && trace.total(.failure) == 0
            else { return finish("fail drawable") }
            canvasChecks += 1
            if phase != .idle && phase != .drained {
                current.active.append(gap)
                guard tick - since < 2 else { return finish("fail timeout \(phase)") }
            }
            switch phase {
            case .warm, .queued: break
            case .idle:
                guard pad.isFirstResponder, pad.viewport.pan == .zero else { return finish("fail idle") }
                idle.append(gap)
                if idle.count == 60 { open() }
            case .opening:
                if activeEditor == nil && !focus(in: pad) {
                    if clock != nil { finish("fail no focus by next callback") }
                    return
                }
                if let editor = activeEditor { lock(editor, in: pad) }
            case .locked:
                if plan[cycle] == .midReturn && pad.viewport.pan == .zero { return }
                close(in: pad)
            case .restoring:
                let pan = pad.viewport.pan
                switch plan[cycle - 1] {
                case .nextFrame: open()
                case .after(let frames):
                    waiting += 1
                    guard waiting >= frames else { return }
                    guard current.ended == cycle else { return finish("fail missing native resignation") }
                    waiting = 0
                    open()
                case .midReturn:
                    if reduced || (pan != previousPan && pan != .zero) {
                        if !reduced { current.reversed += 1 }
                        open()
                    }
                case .finish:
                    guard pad.isFirstResponder, pan == .zero, !pad.input.keyboardOpen,
                        pad.keyboardLayoutGuide.layoutFrame.minY > pad.bounds.height * 0.8
                    else { return }
                    phase = .drained
                    settling = tick
                default: finish("fail order")
                }
            case .drained:
                guard pad.isFirstResponder && !pad.input.keyboardOpen && held() == 0 && pad.viewport.pan == .zero,
                    events().count == firstEvent + 5
                else { return finish("fail late callback") }
                if tick - settling > 0.45 {
                    guard current.started > 0, current.started == current.ended, !current.show.isEmpty,
                        !current.hide.isEmpty
                    else {
                        return finish("fail unbalanced responder")
                    }
                    if let first {
                        // A fast host can hide a redundant UIKit teardown.
                        // Adjacent reversals must share one actual responder.
                        guard first.started == 1 else { return finish("fail redundant focus handoff") }
                        guard current.started == resigned.count else { return finish("fail missing native focus") }
                        let slow = first.slowReopens + current.slowReopens
                        return finish(slow == 0 ? "pass" : "fail reopen exceeded 100 ms")
                    }
                    first = current
                    current = Samples()
                    cycle = 0
                    open()
                }
            }
        }
    }

    func makeUIView(context: Context) -> Probe { Probe(self) }
    func updateUIView(_ view: Probe, context: Context) {}
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stop() }
}
#endif
