#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import InputCore
import SharedProtocol

private extension ButtonID {
    var mouseButton: CGMouseButton {
        switch self { case .primary: .left; case .secondary: .right; case .middle: .center }
    }
    var dragEvent: CGEventType {
        switch self { case .primary: .leftMouseDragged; case .secondary: .rightMouseDragged; case .middle: .otherMouseDragged }
    }
    func clickEvent(down: Bool) -> CGEventType {
        switch self {
        case .primary: down ? .leftMouseDown : .leftMouseUp
        case .secondary: down ? .rightMouseDown : .rightMouseUp
        case .middle: down ? .otherMouseDown : .otherMouseUp
        }
    }
}

/// Quartz does not infer a double click for synthesized events. Both
/// edges need the same count and movement must separate unrelated taps.
struct ClickSequence {
    private var last: (ButtonID, CGPoint, UInt64)?
    private var active: [ButtonID: Int64] = [:]
    mutating func count(button: ButtonID, down: Bool, location: CGPoint, now: UInt64) -> Int64 {
        guard down else { return active.removeValue(forKey: button) ?? 1 }
        let twice = last.map { key, point, time in
            key == button && now >= time && now - time <= 400_000_000 &&
                hypot(point.x - location.x, point.y - location.y) <= 4
        } ?? false
        last = twice ? nil : (button, location, now)
        let count: Int64 = twice ? 2 : 1
        active[button] = count
        return count
    }
}

enum MacGestureEvents {
    static func keyFlags(_ usb: UInt16) -> CGEventFlags {
        // Match the extended flags of the physical arrow and function keys.
        if (79...82).contains(usb) { return [.maskNumericPad, .maskSecondaryFn] }
        if (58...69).contains(usb) { return .maskSecondaryFn }
        return []
    }
    static func scroll(source: CGEventSource, dx: Int32, dy: Int32) -> CGEvent? {
        CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)
    }
    static func notifications(source: CGEventSource) -> (CGEvent, CGEvent)? {
        guard let n = MacKeyboard.keyCode(for: 17),
              let down = CGEvent(keyboardEventSource: source, virtualKey: n, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: n, keyDown: false) else { return nil }
        return (down, up)
    }
}

/// Final pacing at the point of delivery also covers re-grants, a slow
/// permission check or a delayed Quartz call. Never schedule a pending key.
final class MacAppZoom {
    private let lastUp = Locked<UInt64?>(nil)

    func send(increase: Bool, source: CGEventSource, until deadline: UInt64, post: (CGEvent) -> Void) -> Bool {
        guard InputDispatch.onInputQueue,
              let code = MacKeyboard.keyCode(for: increase ? 46 : 45),
              let down = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: false) else { return false }
        // Prepare both edges before sending either. No flagsChanged, wheel,
        // sticky Command state or dependency on a later network packet.
        down.flags = .maskCommand
        up.flags = .maskCommand
        return lastUp.withLock { last in
            let now = Mono.ns
            guard now < deadline else { return false }
            if let last, now < last || now - last < 100_000_000 { return true }
            post(down)
            post(up)
            last = Mono.ns
            return true
        }
    }
}

/// Only constructed for an explicitly selected display. The authorized host uses public Accessibility APIs.
final class MacInputInjector: InputInjector {
    private let display: CGDirectDisplayID, bounds: CGRect
    private var modifiers = Set<UInt16>(), buttons = Set<ButtonID>()
    private var remainder = CGPoint.zero
    private var clicks = ClickSequence()
    private var pointer: DisplayPointer
    private let source: CGEventSource
    private let consent: () -> Bool
    private static let zoom = MacAppZoom()
    static let marker = Int64.random(in: 1...Int64.max)
    init(display: CGDirectDisplayID, consent: @escaping () -> Bool) throws {
        self.consent = consent
        guard let source = CGEventSource(stateID: .privateState), CGDisplayIsActive(display) != 0 else {
            throw Fault.hardware
        }
        self.source = source
        self.display = display
        bounds = CGDisplayBounds(display)
        pointer = try DisplayPointer(bounds: bounds)
    }
    static var permitted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    private var flags: CGEventFlags {
        var flags = CGEventFlags()
        for key in modifiers {
            switch key {
            case 224, 228: flags.insert(.maskControl)
            case 225, 229: flags.insert(.maskShift)
            case 226, 230: flags.insert(.maskAlternate)
            case 227, 231: flags.insert(.maskCommand)
            default: break
            }
        }
        return flags
    }
    private static func publish(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        event.post(tap: .cghidEventTap)
    }
    private func post(_ event: CGEvent, extra: CGEventFlags = []) -> Bool {
        guard InputDispatch.onInputQueue else { return false }
        event.flags = flags.union(extra)
        Self.publish(event)
        return true
    }
    private func cursor(releasing: Bool = false) -> CGPoint? {
        pointer.current(at: Mono.ns, releasing: releasing) { CGEvent(source: nil)?.location }
    }
    func cursor(through: UInt32) -> CursorSample? {
        guard consent(), CGDisplayBounds(display) == bounds,
            let position = CGEvent(source: nil)?.location, bounds.contains(position) else { return nil }
        let p = pointer.confined(position)
        return try? CursorSample(x: (p.x - bounds.minX) / max(1, bounds.width - 1),
                                 y: (p.y - bounds.minY) / max(1, bounds.height - 1),
                                 width: Int(bounds.width), height: Int(bounds.height), through: through)
    }
    private func move(_ point: CGPoint) -> Bool {
        let button: ButtonID? = buttons.contains(.primary) ? .primary : buttons.contains(.secondary) ? .secondary
            : buttons.contains(.middle) ? .middle : nil
        guard let event = CGEvent(
            mouseEventSource: source, mouseType: button?.dragEvent ?? .mouseMoved,
            mouseCursorPosition: pointer.confined(point), mouseButton: button?.mouseButton ?? .left)
        else { return false }
        guard post(event) else { return false }
        pointer.submitted(point, at: Mono.ns)
        return true
    }
    func apply(_ action: Injection) -> Bool { apply(action, until: UInt64.max) }
    func apply(_ action: Injection, until deadline: UInt64) -> Bool {
        let releasing = action.release != nil && !action.isPress
        if !releasing
            && (Mono.ns >= deadline || !consent() || !Self.permitted || CGDisplayBounds(display) != bounds
                || !SessionGuard.onConsole)
        {
            return false
        }
        switch action {
        case .appZoom(let increase):
            guard modifiers.isEmpty, buttons.isEmpty else { return false }
            return Self.zoom.send(increase: increase, source: source, until: deadline, post: Self.publish)
        case .key(let usb, let down):
            guard let code = MacKeyboard.keyCode(for: usb),
                let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            else { return false }
            if usb >= 224 {
                if down { modifiers.insert(usb) } else { modifiers.remove(usb) }
                event.type = .flagsChanged
            }
            return post(event, extra: MacGestureEvents.keyFlags(usb))
        case .notificationCenter:
            guard let events = MacGestureEvents.notifications(source: source) else { return false }
            return post(events.0, extra: .maskSecondaryFn) && post(events.1, extra: .maskSecondaryFn)
        case .button(let button, let down):
            let type = button.clickEvent(down: down)
            guard let location = cursor(releasing: !down),
                let event = CGEvent(
                    mouseEventSource: source, mouseType: type,
                    mouseCursorPosition: location, mouseButton: button.mouseButton)
            else { return false }
            if down { buttons.insert(button) } else { buttons.remove(button) }
            let count = clicks.count(button: button, down: down, location: location, now: Mono.ns)
            event.setIntegerValueField(.mouseEventClickState, value: count)
            guard post(event) else { return false }
            pointer.submitted(location, at: Mono.ns)
            return true
        case .absolute(let p):
            return move(pointer.position(p))
        case .move(let dx, let dy):
            guard let p = cursor() else { return false }
            return move(CGPoint(x: p.x + dx, y: p.y + dy))
        case .scroll(let dx, let dy):
            remainder.x += dx
            remainder.y += dy
            let x = Int32(remainder.x)
            let y = Int32(remainder.y)
            remainder.x -= CGFloat(x)
            remainder.y -= CGFloat(y)
            if x == 0 && y == 0 { return true }
            guard let event = MacGestureEvents.scroll(source: source, dx: x, dy: y),
                  let p = cursor() else { return false }
            event.location = p
            return post(event)
        case .text(let text):
            guard RemoteAction.validText(text) else { return false }
            for units in RemoteAction.textChunks(text) {
                guard Mono.ns < deadline, consent(), Self.permitted, SessionGuard.onConsole else { return false }
                guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
                    let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
                else { return false }
                down.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                up.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                _ = post(down)
                _ = post(up)
            }
            return true
        }
    }
}

public final class SessionGuard: @unchecked Sendable {
    private var observers = [(NotificationCenter, NSObjectProtocol)]()
    private var lockObserver: NSObjectProtocol?
    private let closed = Locked(false)
    private let onChange: (Cutoff) -> Void
    public static var onConsole: Bool {
        guard let snapshot = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return snapshot[kCGSessionOnConsoleKey as String] as? Bool == true
            && snapshot[kCGSessionLoginDoneKey as String] as? Bool == true
    }
    @MainActor public init(watchesDisplays: Bool = true, onChange: @escaping (Cutoff) -> Void) {
        self.onChange = onChange
        let ws = NSWorkspace.shared.notificationCenter
        for (name, why) in [
            (NSWorkspace.screensDidSleepNotification, Cutoff.sleep), (NSWorkspace.willSleepNotification, .sleep),
            (NSWorkspace.sessionDidResignActiveNotification, .userSwitch),
        ] {
            observers.append(
                (ws, ws.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in self?.trip(why) }))
        }
        if watchesDisplays {
            let nc = NotificationCenter.default
            observers.append(
                (
                    nc,
                    nc.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: nil) {
                        [weak self] _ in self?.trip(.geometry)
                    }
                ))
        }
        lockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: nil
        ) { [weak self] _ in self?.trip(.locked) }
    }
    private func trip(_ reason: Cutoff) {
        let first = closed.withLock { v in
            if v { return false }
            v = true
            return true
        }
        if first { onChange(reason) }
    }
    deinit {
        for (c, token) in observers { c.removeObserver(token) }
        if let lockObserver { DistributedNotificationCenter.default().removeObserver(lockObserver) }
    }
}

/// At most one move executing and one replaceable point. A stream edge
/// drains earlier motion before it runs. A datagram from after that edge
/// cannot evict the reliable copy that establishes its fence.
final class InputDispatch: @unchecked Sendable {
    struct Move {
        let packet: Packet
        let barrier: UInt32
        let unreliable: Bool
    }
    private struct State {
        var pending: Move?
        var scheduled = false
    }
    private let state = Locked(State())
    private let queue = DispatchQueue(label: "nearview.pointer", qos: .userInteractive)
    func post(_ move: Move, apply: @escaping @Sendable (Move) -> Void) {
        // The sole control reader serializes reliable posts. A change of
        // pointing mode is a fence: a relative total cannot supersede an
        // absolute point, and an absolute point cannot retire that total.
        if !move.unreliable, let prior = state.snapshot.pending, !prior.unreliable,
           prior.packet.id < move.packet.id, !move.packet.canReplaceMotion(prior.packet) {
            edge { apply(move) }
            return
        }
        state.withLock { s in
            if let prior = s.pending {
                if move.unreliable != prior.unreliable {
                    if move.unreliable { return }
                } else if move.packet.id <= prior.packet.id { return }
            }
            s.pending = move
            guard !s.scheduled else { return }
            s.scheduled = true
            // Publish the job before releasing the lock so a concurrent
            // reliable edge can never overtake an admitted move.
            queue.async { [self] in
                let next = state.withLock { s -> Move? in
                    defer { s.scheduled = false; s.pending = nil }
                    return s.pending
                }
                if let next { apply(next) }
            }
        }
    }
    private static let inputQueue = DispatchSpecificKey<Bool>()
    static var onInputQueue: Bool {
        !Thread.isMainThread && DispatchQueue.getSpecific(key: inputQueue) == true
    }
    private let context = DispatchSpecificKey<Bool>()
    init() {
        queue.setSpecific(key: context, value: true)
        queue.setSpecific(key: Self.inputQueue, value: true)
    }

    // sync may execute on its caller, including the main thread during a
    // local revoke. Dispatch explicitly and drain before returning to preserve
    // the reliable ordering and synchronous ledger cutoff.
    func edge(_ body: @escaping @Sendable () -> Void) {
        if DispatchQueue.getSpecific(key: context) == true { body(); return }
        let done = DispatchSemaphore(value: 0)
        queue.async { body(); done.signal() }
        done.wait()
    }
    func after(_ deadline: DispatchTime, _ body: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: deadline, execute: body)
    }
    func cancel() { state.withLock { $0.pending = nil } }
}

/// A viewer may pause its own grant, but can never authorize a grant.
public final class HostControl: @unchecked Sendable {
    private struct State {
        var authority: InputAuthority?
        var consent = false, token: UInt64 = 0, stopped = false
        var moving = false, draining = 0, paused = false
        var lastCursor: CursorSample?
        var cursorRequest: UInt64?
        var nextRead: UInt64 = 0
        var applied: UInt64 = 0
        var requireProbeAfter: UInt64?
    }
    struct Environment {
        let local: @MainActor () -> Bool
        let console, capture, permitted: () -> Bool
        let make: (CGDirectDisplayID, @escaping () -> Bool) throws -> InputInjector
    }
    private let environment: Environment
    public static var permitted: Bool { MacInputInjector.permitted }
    public var hostInteractiveAuthorized: Bool { state.snapshot.consent }
    public var interactive: Bool { state.withLock { $0.consent && !$0.paused } }
    private let injection = InputDispatch()
    private let state = Locked(State())
    private weak var publisher: Publisher?
    private let display: CGDirectDisplayID?, trace: Trace
    private var guardToken: SessionGuard?
    public var onPermission: ((Bool) -> Void)?
    public var onCriticalCutoff: ((Cutoff) -> Void)?
    @MainActor public convenience init(publisher: Publisher, display: CGDirectDisplayID?, trace: Trace) {
        self.init(publisher: publisher, display: display, trace: trace, environment: Environment(
            local: { Self.localApproval }, console: { SessionGuard.onConsole },
            capture: { CGPreflightScreenCaptureAccess() }, permitted: { Self.permitted },
            make: { try MacInputInjector(display: $0, consent: $1) }))
    }
    @MainActor init(publisher: Publisher, display: CGDirectDisplayID?, trace: Trace, environment: Environment) {
        self.environment = environment
        self.publisher = publisher
        self.display = display
        self.trace = trace
        publisher.onDisplayChange = { [weak self] in
            self?.state.withLock { $0.moving = true }
            self?.revoke(.geometry)
        }
        publisher.onDisplayReady = { [weak self] in self?.state.withLock { $0.moving = false } }
        guardToken = SessionGuard(watchesDisplays: !publisher.offersDisplaySwitching) { [weak self] reason in self?.shutdown(reason) }
        publisher.onPointer = { [weak self] move in
            guard let self else { return }
            let s = state.snapshot
            // A future move cannot displace the reliable absolute point
            // that precedes a click. The next cumulative update repairs loss.
            guard s.consent, !s.paused, s.token == move.grant, UInt64(move.barrier) <= s.applied,
                UInt64(move.sequence) > s.applied, let authority = s.authority,
                let packet = try? move.motion(session: authority.session, geometry: authority.geometry) else { return }
            submit(.init(packet: packet, barrier: move.barrier, unreliable: true))
        }
        publisher.onControl = { [weak self] p in
            guard let self else { return }
            if let point = PointerMove(packet: p, barrier: 0) {
                guard state.snapshot.token == point.grant else { return }
                submit(.init(packet: p, barrier: 0, unreliable: false))
            } else {
                injection.edge { self.receive(p) }
            }
        }
        // Expiry can emit emergency releases. Serialize those with normal
        // input as well, even when the watchdog initiates the cutoff.
        publisher.onTick = { [weak self] time in
            guard let self else { return }
            injection.edge { self.tick(time) }
        }
    }
    private func submit(_ move: InputDispatch.Move) {
        injection.post(move) { [weak self] next in self?.receive(next.packet, after: next.barrier) }
    }
    /// Host approvals must not originate from the viewer's own synthesized
    /// clicks or keystrokes, even after a control lease has been granted.
    @MainActor public static var localApproval: Bool {
        guard let event = NSApp.currentEvent, [.leftMouseUp, .leftMouseDown, .keyDown, .keyUp].contains(event.type),
            let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUserData) != MacInputInjector.marker,
            cg.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid())
        else { return false }
        return SessionGuard.onConsole
    }
    @MainActor public func enableFromLocalAction(remember: Bool = true) throws {
        guard environment.local() else { throw Fault.unauthorized }
        guard environment.permitted() else {
            _ = CGRequestPostEventAccess()
            throw Fault.unauthorized
        }
        try grant(local: true, remember: remember)
    }
    @MainActor public func keepAcrossReconnects(_ keep: Bool) throws {
        try state.withLock { s in
            guard keep else { publisher?.approval?.forget(); return }
            guard environment.local(), !s.stopped, s.consent, environment.permitted(),
                let publisher, let scope = publisher.approvalScope,
                publisher.approval?.remember(scope.generation, peer: scope.peer) == true
            else { throw Fault.unauthorized }
            publisher.approval?.setPaused(s.paused, generation: scope.generation, peer: scope.peer)
        }
    }
    private func target(_ publisher: Publisher) -> CGDirectDisplayID? {
        guard let display, publisher.acceptsInput, publisher.session != 0, !publisher.waitingForPicture else {
            return nil
        }
        return publisher.negotiated.contains(.multiDisplay) ? publisher.controlDisplay : display
    }
    private func grant(local: Bool, remember: Bool) throws {
        guard let publisher, let screen = target(publisher),
            environment.console(), environment.capture(), environment.permitted() else { throw Fault.unauthorized }
        let generation = publisher.geometry.generation
        // Even a same-size switch needs a new injector with fresh CGDisplayBounds.
        let adapter = try environment.make(screen) { [weak self] in
            self?.state.withLock { $0.consent && !$0.stopped && !$0.moving } ?? false
        }
        let authority = try InputAuthority(
            session: publisher.session, geometry: generation, injector: adapter, trace: trace)
        try state.withLock { s in
            guard !s.stopped, !s.moving, s.draining == 0, !s.consent, publisher.geometry.generation == generation,
                target(publisher) == screen, environment.permitted() else { throw Fault.state }
            if !local {
                guard publisher.keepsInteractive, s.requireProbeAfter.map({ publisher.lastProbe > $0 }) ?? true
                else { throw Fault.unauthorized }
            }
            let paused = !local && publisher.approval?.paused == true
            guard !paused || publisher.supportsPause else { throw Fault.unauthorized }
            let p = try authority.enableLocally(now: Mono.ns, permitted: true, paused: paused)
            var reader = Reader(p.body)
            let token = try reader.read(UInt64.self)
            try publisher.send(p.kind, id: p.id, body: p.body)
            if local {
                if remember, let scope = publisher.approvalScope {
                    publisher.approval?.remember(scope.generation, peer: scope.peer)
                } else {
                    publisher.approval?.forget()
                }
            }
            s.token = token
            s.applied = 0
            s.authority = authority
            s.requireProbeAfter = nil
            s.consent = true
            s.paused = paused
            s.lastCursor = nil
            s.cursorRequest = nil
            s.nextRead = 0
        }
        onPermission?(interactive)
    }
    private func tick(_ time: UInt64) {
        guard environment.console() else { shutdown(.userSwitch); return }
        guard environment.capture() else { shutdown(.permission); return }
        let s = state.snapshot
        guard !s.stopped, let publisher else { return }
        let keep = publisher.keepsInteractive
        guard s.consent || keep else { return }
        guard environment.permitted() else { shutdown(.permission); return }
        guard let authority = s.authority else {
            guard keep, !s.moving, s.draining == 0, target(publisher) != nil,
                s.requireProbeAfter.map({ publisher.lastProbe > $0 }) ?? true else { return }
            do { try grant(local: false, remember: true) }
            catch Fault.state, Fault.unauthorized { return }
            catch { shutdown(.disconnect) }
            return
        }
        if let p = authority.tick(now: time, localConsent: s.consent, permitted: true, continuingApproval: keep) {
            do { try publisher.send(p.kind, id: p.id, body: p.body) } catch { shutdown(.disconnect) }
        }
        if !authority.hostInteractiveAuthorized { revoke(authority.lastCutoff ?? .expired, matching: authority); return }
    }

    // Only accepted relative (Trackpad) travel creates work. Sample after
    // posting, on the injection queue, so the final position is included
    // even if the finger lifts between rate-limited reads. No periodic poll.
    private func reconcile(_ move: PointerMove, authority: InputAuthority) {
        guard publisher?.supportsPause == true else { return }
        let id = UInt64(move.sequence)
        let deadline = state.withLock { s -> UInt64? in
            guard s.authority === authority, s.consent, !s.paused else { return nil }
            if move.absolute {
                s.cursorRequest = nil
                s.lastCursor = nil
                return nil
            }
            guard s.cursorRequest == nil else { return nil }
            s.cursorRequest = id
            return max(s.nextRead, Mono.ns + 8_000_000)
        }
        guard let deadline else { return }
        injection.after(DispatchTime(uptimeNanoseconds: deadline)) { [weak self, weak authority] in
            guard let self, let authority else { return }
            let active = state.withLock { s -> Bool in
                guard s.authority === authority, s.cursorRequest == id, s.consent, !s.paused else { return false }
                s.cursorRequest = nil
                s.nextRead = Mono.ns + 52_000_000
                return true
            }
            guard active, let sample = authority.cursor(now: Mono.ns) else { return }
            let changed = state.withLock { s -> Bool in
                guard s.authority === authority, s.consent, !s.paused else { return false }
                if let last = s.lastCursor, sample.x == last.x && sample.y == last.y { return false }
                s.lastCursor = sample
                return true
            }
            if changed { try? publisher?.send(.cursor, id: move.grant, body: sample.wire) }
        }
    }

    private func receive(_ packet: Packet, after barrier: UInt32 = 0) {
        let s = state.snapshot
        guard !s.stopped, s.consent, let authority = s.authority else { return }
        if packet.kind == .release {
            revoke(.background, matching: authority)
            return
        }
        if authority.receive(packet, now: Mono.ns, permitted: environment.permitted() && environment.console(),
                             after: barrier, trackpadEnabled: publisher?.supportsTrackpad == true) {
            if packet.kind != .heartbeat {
                state.withLock { if $0.authority === authority { $0.applied = packet.id } }
            }
            if packet.kind == .viewerInput {
                let paused = !authority.viewerInputEnabled
                state.withLock { current in
                    guard current.authority === authority else { return }
                    current.paused = paused
                    current.lastCursor = nil
                    current.cursorRequest = nil
                    if let publisher, publisher.keepsInteractive, let scope = publisher.approvalScope {
                        publisher.approval?.setPaused(paused, generation: scope.generation, peer: scope.peer)
                    }
                }
                onPermission?(interactive)
            } else if let move = PointerMove(packet: packet, barrier: 0) {
                trace.features.pipeline.pointer()
                reconcile(move, authority: authority)
            } else if packet.kind == .input {
                publisher?.noteInput()
            }
        }
        if !authority.hostInteractiveAuthorized { revoke(authority.lastCutoff ?? .expired, matching: authority) }
    }
    public func revoke(_ reason: Cutoff) { revoke(reason, matching: nil) }

    private func revoke(_ reason: Cutoff, matching: InputAuthority?) {
        // Never hold the control lock while emptying the injection ledger.
        // An old heartbeat task must not revoke a replacement authority.
        let old = state.withLock { s -> State? in
            if let matching, matching !== s.authority { return nil }
            switch reason {
            case .disconnect, .geometry: break
            case .background: s.requireProbeAfter = .max
            case .expired: s.requireProbeAfter = Mono.ns
            default: publisher?.approval?.forget()
            }
            let old = s
            s.draining += 1
            s.consent = false
            s.paused = false
            s.lastCursor = nil
            s.cursorRequest = nil
            s.token = 0
            s.authority = nil
            return old
        }
        guard let old else { return }
        defer { state.withLock { $0.draining -= 1 } }
        injection.cancel()
        if let authority = old.authority { injection.edge { authority.revoke(reason, terminal: true) } }
        if old.authority?.releaseFailures ?? 0 > 0 { publisher?.approval?.forget() }
        if old.token != 0 {
            try? publisher?.send(.revoke, id: nonce(), body: words(old.token))
            onPermission?(false)
        }
    }
    public func shutdown(_ reason: Cutoff) {
        let first = state.withLock { s in
            if s.stopped { return false }
            s.stopped = true
            return true
        }
        guard first else { return }
        trace.metrics?.issue(.cutoff(reason))
        revoke(reason)
        if reason != .disconnect && reason != .stop { onCriticalCutoff?(reason) }
        publisher?.stop(reason == .disconnect || reason == .stop ? .closed : .unauthorized)
    }
    deinit { shutdown(.stop) }
}
#endif
