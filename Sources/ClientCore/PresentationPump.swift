import Foundation
import MediaCore
import SharedProtocol

#if os(macOS)
import QuartzCore
#endif

/// Exactly one possible drawable wait per surface. The mailbox remains replaceable
/// throughout that wait. This class never blocks its producer, main thread or Stop.
public final class PresentationPump: @unchecked Sendable {
    public typealias Submit = (RawFrame, @escaping (Bool) -> Void) throws -> Bool
    public typealias Acquire = () -> Submit?
    private struct State {
        var visible = false, stopped = false, scheduled = false, layoutQueued = false
        #if os(macOS)
        var pendingSync: Bool?
        #endif
        var generation: UInt64 = 0, watchdog: UInt64 = 0, subscriber: UInt64 = 0
    }
    private let state = Locked(State())
    private let queue = DispatchQueue(label: "nearview.drawable", qos: .userInteractive)
    private let inbox: FrameMailbox, trace: Trace, acquire: Acquire, paced: Bool
    private let arm: () -> Void, failure: () -> Void
    private let redraw: Acquire?
    // The serial queue owns the following fields. Earlier presentation callbacks
    // retain only the frame ID, not a queue of decoded pixel buffers.
    private var submitted: RawFrame?
    private var awaitingDisplay: UInt64?
    private var displayTicket: UInt64 = 0
    private var retryID: UInt64 = 0
    private var retries = 0, backoffs = 0

    public init(
        inbox: FrameMailbox, trace: Trace, paced: Bool = false,
        arm: @escaping () -> Void = {}, failure: @escaping () -> Void = {}, redraw: Acquire? = nil,
        acquire: @escaping Acquire
    ) {
        self.inbox = inbox
        self.trace = trace
        self.paced = paced
        self.arm = arm
        self.failure = failure
        self.acquire = acquire
        self.redraw = redraw
        let token = inbox.bind { [weak self] in self?.wake() }
        state.withLock { $0.subscriber = token }
    }
    #if os(macOS)
    /// Serialize changes with nextDrawable and submission on this surface. Keep
    /// only the last request, even when a drawable is unavailable for a while.
    public func setDisplaySync(_ enabled: Bool, on layer: CAMetalLayer) {
        let schedule = state.withLock { s in
            guard !s.stopped else { return false }
            let first = s.pendingSync == nil
            s.pendingSync = enabled
            return first
        }
        guard schedule else { return }
        queue.async { [weak self, weak layer] in
            guard let self, let layer else { return }
            let value = self.state.withLock { s -> Bool? in
                defer { s.pendingSync = nil }
                return s.stopped ? nil : s.pendingSync
            }
            guard let value else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.displaySyncEnabled = value
            CATransaction.commit()
            self.trace.metrics?.setDisplay(layer.displaySyncEnabled ? .on : .off)
        }
    }
    #endif
    /// Coalesce layout changes with the same serial drawable consumer.
    /// Repainting an idle desktop never increments video/presentation metrics.
    public func layoutChanged() { repaint(after: 0) }
    private func repaint(after attempts: Int) {
        guard let redraw else { return }
        let queued = state.withLock { s -> Bool in
            guard !s.stopped, s.visible, !s.layoutQueued else { return false }
            s.layoutQueued = true
            return true
        }
        guard queued else { return }
        queue.asyncAfter(deadline: .now() + .milliseconds(attempts * 8)) { [weak self] in
            guard let self else { return }
            let before = self.state.withLock { s in
                s.layoutQueued = false
                return s
            }
            guard before.visible, !before.stopped, self.inbox.still(for: before.subscriber) != nil else { return }
            let draw = redraw()
            let current = self.state.snapshot
            guard current.visible, !current.stopped, current.generation == before.generation,
                let frame = self.inbox.still(for: current.subscriber) else { return }
            do {
                if try draw?(frame, { _ in }) != true, attempts < 3 { self.repaint(after: attempts + 1) }
            } catch { self.failure() }
        }
    }
    public func setVisible(_ value: Bool) {
        let changed = state.withLock { s -> Bool in
            guard !s.stopped, value != s.visible else { return false }
            s.visible = value
            s.generation &+= 1
            s.watchdog = 0
            return true
        }
        if changed {
            trace.mark(value ? .visible : .hidden)
            if value { wake() }
        }
    }
    public func stop() {
        let old = state.withLock { s -> UInt64 in
            guard !s.stopped else { return 0 }
            s.stopped = true
            s.visible = false
            s.generation &+= 1
            s.watchdog = 0
            return s.subscriber
        }
        guard old != 0 else { return }
        inbox.unbind(old)
        queue.async { [weak self] in self?.submitted = nil }
    }
    private func wake() {
        let s = state.snapshot
        guard s.visible, !s.stopped, inbox.pending(for: s.subscriber) else { return }
        if paced {
            let ticket = nonce()
            let install = state.withLock { current -> Bool in
                guard current.visible, !current.stopped, current.watchdog == 0 else { return false }
                current.watchdog = ticket
                return true
            }
            if install {
                arm()
                // A paused, detached or throttled display link must not strand a
                // single pending frame. The fallback is independent of its ticks.
                queue.asyncAfter(deadline: .now() + .milliseconds(36)) { [weak self] in
                    guard let self, self.state.snapshot.watchdog == ticket else { return }
                    self.trace.mark(.displayFallback)
                    self.pulse()
                }
            }
        } else {
            request()
        }
    }
    public func pulse() {
        state.withLock { $0.watchdog = 0 }
        request()
    }
    private func request() {
        let first = state.withLock { s -> Bool in
            guard s.visible, !s.stopped, !s.scheduled, inbox.pending(for: s.subscriber) else { return false }
            s.scheduled = true
            return true
        }
        if first { queue.async { [weak self] in self?.service() } }
    }
    private func service() {
        var delayed = false
        let before = state.snapshot
        if before.visible, !before.stopped, inbox.pending(for: before.subscriber) {
            autoreleasepool {
                let started = Mono.ns
                let submission = acquire()
                let obtained = Mono.ns
                let current = state.snapshot
                guard current.visible, !current.stopped, before.generation == current.generation else { return }
                guard let submission else {
                    trace.mark(.failure, count: 8)
                    delayed = true
                    return
                }
                guard let frame = inbox.pop(consumer: before.subscriber) else { return }
                let id = frame.id
                trace.mark(.drawableWait, id, count: Int((obtained - started) / 1000), at: obtained)
                do {
                    let didSubmit = try submission(frame) { [weak self] shown in
                        self?.queue.async { [weak self] in self?.completed(id: id, shown: shown) }
                    }
                    if didSubmit {
                        if redraw != nil { inbox.retainForLayout(frame, consumer: before.subscriber) }
                        #if !targetEnvironment(simulator)
                        submitted = frame
                        #if os(iOS)
                        let onePresentation = true
                        #else
                        let onePresentation = trace.features.path.snapshot?.link == .wan
                        #endif
                        if onePresentation {
                            // Keep the mailbox replaceable until the previous
                            // presentation actually completes. A lost callback
                            // must not wedge a reattached or occluded surface.
                            awaitingDisplay = id
                            displayTicket &+= 1
                            let ticket = displayTicket
                            queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
                                guard let self, self.displayTicket == ticket, self.awaitingDisplay == id else { return }
                                self.trace.mark(.displayFallback)
                                self.awaitingDisplay = nil
                                self.finish()
                            }
                        }
                        if retryID != id {
                            retryID = id
                            retries = 0
                        }
                        #endif
                    } else {
                        if !inbox.restore(frame, consumer: before.subscriber) {
                            if let newer = inbox.pendingID, newer > id { trace.dropForFreshness(.viewer) }
                        } else {
                            trace.mark(.gpuBusy, id)
                            delayed = true
                        }
                    }
                } catch {
                    trace.mark(.failure, id, count: 3)
                    stop()
                    failure()
                }
            }
        }
        if delayed {
            backoffs = min(backoffs + 1, 5)
            queue.asyncAfter(deadline: .now() + .milliseconds(1 << backoffs)) { [weak self] in self?.finish() }
        } else {
            backoffs = 0
            if awaitingDisplay == nil { finish() }
        }
    }
    private func finish() {
        state.withLock { $0.scheduled = false }
        // Recheck after disarming, including when a submission raced the wake-up.
        // If the next submit happens after this check the mailbox sends its own wake.
        wake()
    }
    private func completed(id: UInt64, shown: Bool) {
        if awaitingDisplay == id {
            awaitingDisplay = nil
            finish()
        }
        guard submitted?.id == id else { return }
        guard !shown, !state.snapshot.stopped, retries < 2 else {
            submitted = nil
            return
        }
        retries += 1
        // A brand-new surface may discard more than one drawable during a
        // single display interval. Never consume the entire retry budget in
        // that interval, and never delay a newer decoded frame.
        let delay = retries == 1 ? 8 : 17
        queue.asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
            guard let self, let frame = self.submitted, frame.id == id else { return }
            self.submitted = nil
            let s = self.state.snapshot
            if !s.stopped && self.inbox.restore(frame, consumer: s.subscriber) {
                self.trace.mark(.drawableRetry, id)
            }
        }
    }
    deinit { inbox.unbind(state.snapshot.subscriber) }
}
