import ClientCore
import CoreVideo
import Foundation
import MediaCore
import SharedProtocol

/// Headless tests share the real admission state machine. No synthetic
/// completion here is ever recorded as a measured presentation.
public enum PresentationChecks {
    private static func pixel() throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil, &pixel) == kCVReturnSuccess, let pixel
        else { throw Fault.hardware }
        return pixel
    }
    public static func refreshDemand() throws {
        var demand = RefreshDemand()
        try require(!demand.active(at: 0), "idle viewer requested high cadence")
        try require(demand.submitted(at: 1) && demand.active(at: 1), "first frame failed to wake")
        for n in 1...120 {
            let t = UInt64(n) * 16_666_667
            try require(!demand.submitted(at: t) && demand.active(at: t + 8_333_333), "extra wake or early pause")
        }
        let last: UInt64 = 120 * 16_666_667
        try require(demand.active(at: last - 1), "concurrent clock sample caused an early pause")
        try require(
            demand.active(at: last + 249_999_999) && !demand.active(at: last + 250_000_000),
            "refresh hint survived inactivity")
        try require(demand.submitted(at: last + 260_000_000), "new burst failed to rearm")
    }
    public static func finalCounters() throws {
        let image = try pixel()
        let inbox = FrameMailbox()
        inbox.submit(RawFrame(id: 1, pixel: image))
        inbox.submit(RawFrame(id: 2, pixel: image))
        inbox.close()
        inbox.close()
        try require(inbox.dropped == 1 && inbox.pop() == nil, "closed mailbox lost drop count or retained image")
        let trace = try Trace()
        trace.mark(.f9, 3, event: 2)
        trace.mark(.gpuDone, 3)
        try require(trace.lastPresentedEvent == nil, "decode or GPU work counted as presentation")
        trace.mark(.f11, 3, event: 2)
        trace.mark(.f11, 2, event: 1)
        try require(trace.lastPresentedEvent == 2, "late callback rewound presentation acknowledgment")
    }
    public static func initialPicture() throws {
        let trace = try Trace()
        trace.mark(.f9, 1)
        trace.mark(.f10, 1)
        trace.mark(.gpuDone, 1)
        trace.mark(.failure, 1, count: 2)
        try require(
            !InteractiveLab.pictureReady(trace, by: Mono.ns + 2_000_000),
            "a discarded drawable or GPU completion unlocked input")
        // Unit-test trace only. No fixture marker is written to any trial output.
        trace.mark(.f11, 2)
        try require(InteractiveLab.pictureReady(trace, by: Mono.ns), "missed an existing picture")
    }
    public static func sustainedBackpressure() throws {
        let trace = try Trace()
        let inbox = FrameMailbox()
        let image = try pixel()
        let waiting = DispatchSemaphore(value: 0)
        let allow = DispatchSemaphore(value: 0)
        let sent = DispatchSemaphore(value: 0)
        let seen = Locked([UInt64]())
        let pump = PresentationPump(inbox: inbox, trace: trace) {
            waiting.signal()
            guard allow.wait(timeout: .now() + 2) == .success else { return nil }
            return { frame, complete in
                seen.withLock { $0.append(frame.id) }
                complete(true)
                sent.signal()
                return true
            }
        }
        defer { pump.stop() }
        pump.setVisible(true)
        // 64 stalls and 16,384 arrivals. The next burst can start before
        // the previous submit returns. Missing that wake would time out.
        for burst: UInt64 in 0..<64 {
            let base = burst * 256
            inbox.submit(RawFrame(id: base + 1, pixel: image))
            try require(waiting.wait(timeout: .now() + 2) == .success, "drawable wait was stranded")
            for i: UInt64 in 2...256 { inbox.submit(RawFrame(id: base + i, pixel: image)) }
            inbox.submit(RawFrame(id: base + 12, pixel: image))
            try require(
                inbox.pendingID == base + 256 && seen.snapshot.count == Int(burst),
                "stale, unbounded, or parallel presentation")
            allow.signal()
            try require(
                sent.wait(timeout: .now() + 2) == .success && seen.snapshot.last == base + 256,
                "presented a stale frame after backpressure")
        }
        try require(
            inbox.pendingID == nil && inbox.dropped == 64 * 255 && trace.total(.failure) == 0
                && trace.total(.drawableWait) == 64 && trace.total(.f11) == 0, "presentation accounting")
    }

    public static func lastStaticFrame() throws {
        let inbox = FrameMailbox()
        let trace = try Trace()
        let attempts = Locked(0)
        let image = try pixel()
        let finished = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: inbox, trace: trace) {
            let attempt = attempts.withLock { n -> Int in
                n += 1
                return n
            }
            if attempt == 1 { return nil }  // simulated drawable timeout
            return { frame, presented in
                guard frame.id == 88 else { throw Fault.stale }
                if attempt == 2 { return false }  // both GPU slots busy
                presented(attempt == 4)  // drawable discarded, then actually shown
                if attempt == 4 { finished.signal() }
                return true
            }
        }
        defer { pump.stop() }
        inbox.submit(RawFrame(id: 88, pixel: image))
        pump.setVisible(true)
        try require(
            finished.wait(timeout: .now() + 2) == .success && attempts.snapshot == 4 && trace.total(.failure) == 1
                && trace.total(.gpuBusy) == 1 && trace.total(.drawableRetry) == 1 && inbox.pendingID == nil
                && trace.total(.f11) == 0, "static frame lost without next decode")
    }

    public static func retryBudget() throws {
        let inbox = FrameMailbox()
        let trace = try Trace()
        let image = try pixel()
        let attempts = Locked([UInt64]())
        let submitted = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: inbox, trace: trace) {
            return { _, complete in
                attempts.withLock { $0.append(Mono.ns) }
                complete(false)
                submitted.signal()
                return true
            }
        }
        defer { pump.stop() }
        inbox.submit(RawFrame(id: 21, pixel: image))
        pump.setVisible(true)
        for _ in 0..<3 {
            try require(submitted.wait(timeout: .now() + 2) == .success, "missing static retry")
        }
        try require(submitted.wait(timeout: .now() + .milliseconds(65)) == .timedOut, "unbounded static retry")
        let times = attempts.snapshot
        try require(
            times.count == 3 && times[2] - times[0] >= 20_000_000 && trace.total(.drawableRetry) == 2
                && trace.total(.f11) == 0 && inbox.pendingID == nil,
            "retry burst, stale pending frame or fabricated presentation")
    }

    public static func retrySuperseded() throws {
        let inbox = FrameMailbox()
        let trace = try Trace()
        let image = try pixel()
        let ids = Locked([UInt64]())
        let done = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: inbox, trace: trace) {
            return { frame, complete in
                ids.withLock { $0.append(frame.id) }
                if frame.id == 7 {
                    complete(false)
                    inbox.submit(RawFrame(id: 8, pixel: image))
                } else {
                    complete(true)
                    done.signal()
                }
                return true
            }
        }
        defer { pump.stop() }
        pump.setVisible(true)
        inbox.submit(RawFrame(id: 7, pixel: image))
        try require(done.wait(timeout: .now() + 2) == .success, "new frame stalled behind retry")
        try require(
            done.wait(timeout: .now() + .milliseconds(55)) == .timedOut && ids.snapshot == [7, 8]
                && trace.total(.drawableRetry) == 0 && inbox.pendingID == nil,
            "discarded predecessor replayed")
    }

    public static func missedTick() throws {
        let box = FrameMailbox()
        let trace = try Trace()
        let image = try pixel()
        let submitted = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: box, trace: trace, paced: true) {
            return { frame, complete in
                guard frame.id == 2 else { throw Fault.stale }
                complete(true)
                submitted.signal()
                return true
            }
        }
        defer { pump.stop() }
        box.submit(RawFrame(id: 1, pixel: image))
        pump.pulse()
        box.submit(RawFrame(id: 2, pixel: image))
        try require(box.pendingID == 2, "unexpected hidden rendering")
        pump.setVisible(true)  // no display-link callback, no further frame
        try require(
            submitted.wait(timeout: .now() + 2) == .success && trace.total(.displayFallback) == 1
                && trace.total(.visible) == 1 && box.pendingID == nil, "paused display link stalled")
    }

    public static func lateFrameCutoff() throws {
        let inbox = FrameMailbox()
        let image = try pixel()
        let calls = Locked(0)
        let token = inbox.bind { calls.withLock { $0 += 1 } }
        let old = RawFrame(id: 1, pixel: image)
        inbox.submit(old)
        _ = inbox.pop(consumer: token)
        inbox.reset()
        inbox.submit(RawFrame(id: 1, pixel: image))
        try require(inbox.pop(consumer: token) == nil && calls.snapshot == 1, "old viewport stole a frame")
        let fresh = inbox.bind { calls.withLock { $0 += 1 } }
        try require(
            inbox.pop(consumer: fresh) != nil && !inbox.restore(old, consumer: token),
            "old completion crossed a generation")
        inbox.close()
        inbox.reset()
        inbox.submit(RawFrame(id: 2, pixel: image))
        let late = inbox.bind { calls.withLock { $0 += 1 } }
        try require(
            inbox.pop() == nil && calls.snapshot == 2 && !inbox.pending(for: late),
            "frame returned after terminal Stop")
    }

    public static func replaceSurface() throws {
        let box = FrameMailbox()
        let trace = try Trace()
        let image = try pixel()
        let entered = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let wrong = Locked(false)
        let stale = PresentationPump(inbox: box, trace: trace) {
            entered.signal()
            _ = unblock.wait(timeout: .now() + 2)
            return { _, _ in
                wrong.withLock { $0 = true }
                return true
            }
        }
        stale.setVisible(true)
        box.submit(RawFrame(id: 1, pixel: image))
        try require(entered.wait(timeout: .now() + 2) == .success, "old drawable wait")
        stale.setVisible(false)
        let fresh = PresentationPump(inbox: box, trace: trace) {
            return { frame, complete in
                if frame.id != 2 { wrong.withLock { $0 = true } }
                complete(true)
                done.signal()
                return true
            }
        }
        defer { fresh.stop() }
        stale.stop()
        stale.stop()
        unblock.signal()
        box.submit(RawFrame(id: 2, pixel: image))
        fresh.setVisible(true)
        try require(
            done.wait(timeout: .now() + 2) == .success && !wrong.snapshot && box.pendingID == nil,
            "dismantle removed the new observer")
        let consumer = box.bind(nil)
        let frame = RawFrame(id: 3, pixel: image)
        box.submit(frame)
        _ = box.pop(consumer: consumer)
        box.reset()
        try require(!box.restore(frame, consumer: consumer), "restored a frame from a previous geometry")
        box.submit(RawFrame(id: 4, pixel: image))
        let replacement = box.bind(nil)
        box.unbind(consumer)
        try require(
            box.pop(consumer: consumer) == nil && box.pop(consumer: replacement)?.id == 4,
            "stale observer stole a fresh frame")
    }
}
