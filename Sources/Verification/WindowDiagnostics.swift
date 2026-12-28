#if os(macOS)
import AppKit
import ClientCore
import Metal
import QuartzCore
import SharedProtocol

/// Deliberately hide just the lab window or occupy its drawable pool. Neither
/// intervention is eligible for an uninterrupted latency result.
@MainActor final class WindowDiagnostics {
    private var timer: DispatchSourceTimer?
    private var last: UInt64 = 0, worst: UInt64 = 0
    private var name = ""
    private weak var trace: Trace?
    struct Sample: Codable {
        var start: UInt64 = 0, end: UInt64 = 0
        var decodedBefore = 0, decodedAfter = 0, submittedBefore = 0, submittedAfter = 0
        var held = 0
        var mainGapMS = 0.0
        var submittedAtStop = 0
        var presentedAtStop = 0
    }
    private let data = Locked(Sample())
    var verified: Bool {
        let d = data.snapshot
        return d.start > 0 && d.end > d.start && d.held > 0 && d.decodedAfter > d.decodedBefore
            && d.submittedAtStop > d.submittedAfter
    }
    func start(window: NSWindow, canvas: NSView, trace: Trace, pressure: Bool, cover: Bool) {
        guard pressure || cover else { return }
        self.trace = trace
        self.name = cover ? "cover" : "pressure"
        let beat = DispatchSource.makeTimerSource(queue: .main)
        beat.schedule(deadline: .now(), repeating: .milliseconds(8), leeway: .microseconds(100))
        beat.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Mono.ns
            if self.last > 0 { self.worst = max(self.worst, now - self.last) }
            self.last = now
        }
        timer = beat
        beat.resume()
        let state = data
        let begin = { (count: Int) in
            state.withLock {
                $0.held = count
                $0.start = Mono.ns - trace.origin
                $0.decodedBefore = trace.total(.f9)
                $0.submittedBefore = trace.total(.f10)
            }
        }
        let end = {
            state.withLock {
                $0.end = Mono.ns - trace.origin
                $0.decodedAfter = trace.total(.f9)
                $0.submittedAfter = trace.total(.f10)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if cover {
                begin(1)
                window.orderOut(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.25) {
                    end()
                    window.orderFrontRegardless()
                }
            } else if let layer = canvas.layer?.sublayers?.compactMap({ $0 as? CAMetalLayer }).first {
                let count = layer.maximumDrawableCount - 1
                DispatchQueue.global(qos: .userInteractive).async {
                    autoreleasepool {
                        var held = [CAMetalDrawable]()
                        for _ in 0..<count {
                            if let drawable = layer.nextDrawable() { held.append(drawable) }
                        }
                        begin(held.count)
                        Thread.sleep(forTimeInterval: 0.24)
                        end()
                        withExtendedLifetime(held) {}
                    }
                }
            }
        }
    }
    func stop() {
        guard let trace else { return }
        timer?.cancel()
        data.withLock {
            $0.mainGapMS = Double(worst) / 1e6
            $0.submittedAtStop = trace.total(.f10)
            $0.presentedAtStop = trace.total(.f11)
        }
        let d = data.snapshot
        print(
            "Induced \(name) held \(d.held), decoded \(d.decodedAfter - d.decodedBefore), submitted \(d.submittedAfter - d.submittedBefore), main gap \(d.mainGapMS) ms"
        )
        let url = URL(fileURLWithPath: ".build/" + name + "-diagnostics.json")
        try? JSONEncoder().encode(d).write(to: url, options: .atomic)
    }
}
#endif
