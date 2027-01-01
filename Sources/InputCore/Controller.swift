import Foundation
import SharedProtocol

/// Viewed on a single foreground device. Can acknowledge the host, never author a grant.
public final class RemoteController: @unchecked Sendable {
    /// Fixed-point totals go on the wire. Retain the sub-unit remainder locally,
    /// so many very small gestures reconcile to the same distance as a single one.
    private struct MotionTotal {
        private var x = 0.0, y = 0.0
        mutating func add(dx: Double, dy: Double, scroll: Bool) -> RemoteAction? {
            let limit = Double(Int64(1) << 42)
            let nextX = x + dx * 64
            let nextY = y + dy * 64
            guard abs(nextX) <= limit, abs(nextY) <= limit else { return nil }
            let before = (Int64(x.rounded()), Int64(y.rounded()))
            let after = (Int64(nextX.rounded()), Int64(nextY.rounded()))
            guard abs(after.0 - before.0) <= 1_048_576, abs(after.1 - before.1) <= 1_048_576 else { return nil }
            x = nextX
            y = nextY
            guard before != after else { return nil }
            return scroll ? .scroll(after.0, after.1) : .relative(after.0, after.1)
        }
    }
    /// A local input lifetime. Compare this value before sending a delayed
    /// gesture, key repeat, draft, or cleanup. It contains no wire grant.
    public struct Lease: Equatable, Sendable {
        fileprivate let controller: ObjectIdentifier
        fileprivate let session, edition: UInt64
    }
    private struct State {
        var edition: UInt64 = 0
        var generation: UInt64 = 0, token: UInt64 = 0, event: UInt64 = 0
        var motion = MotionTotal(), wheel = MotionTotal()
        var available = true, paused = false, supportsPause = false
        var supportsMiddle = false
        var trackpadPlatform: String?
        var pad: TrackpadTranslator?
        var cursor: CursorSample?
    }
    private let state = Locked(State())
    private let transmit: (Packet) -> Bool
    public let session: UInt64
    private let trace: Trace
    public init(session: UInt64, trace: Trace, send: @escaping (Packet) -> Bool) {
        self.session = session
        self.trace = trace
        transmit = send
    }
    private func lease(_ state: State) -> Lease? {
        guard state.available, !state.paused, state.token != 0 else { return nil }
        return Lease(controller: ObjectIdentifier(self), session: session, edition: state.edition)
    }
    public var lease: Lease? { lease(state.snapshot) }
    public var hostInteractiveAuthorized: Bool { state.withLock { $0.available && $0.token != 0 } }
    public var viewerInputEnabled: Bool { state.withLock { $0.available && $0.token != 0 && !$0.paused } }
    public var interactive: Bool { viewerInputEnabled }
    public var trackpadPlatform: String? { state.snapshot.trackpadPlatform }
    public var supportsMiddleButton: Bool { state.snapshot.supportsMiddle }
    public var canToggle: Bool { state.withLock { $0.available && $0.token != 0 && $0.supportsPause } }
    public var cursor: CursorSample? { state.snapshot.cursor }
    public var lastEvent: UInt64 { state.snapshot.event }
    @discardableResult public func setInputEnabled(_ enabled: Bool) -> Bool {
        let packet = state.withLock { s -> Packet? in
            guard s.available, s.token != 0, s.supportsPause, s.paused == enabled, s.event < .max else { return nil }
            s.edition &+= 1
            s.pad?.reset()
            s.paused = !enabled
            s.cursor = nil
            s.motion = MotionTotal()
            s.wheel = MotionTotal()
            s.event += 1
            return try? Packet(.viewerInput, session: session, id: s.event,
                               body: words(s.token, s.generation) + Data([enabled ? 1 : 0]))
        }
        guard let packet else { return false }
        guard transmit(packet) else { invalidate(); return false }
        return true
    }
    public func setGeometry(_ generation: UInt64) {
        state.withLock { s in
            s.cursor = nil
            s.edition &+= 1
            s.pad?.reset()
            s.generation = generation
            s.token = 0
        }
    }
    public func receive(_ p: Packet) throws {
        guard p.session == session else { throw Fault.stale }
        let reply = try state.withLock { s -> Packet? in
            guard s.available, s.generation != 0 else { throw Fault.unauthorized }
            var reader = Reader(p.body)
            switch p.kind {
            case .pipeline:
                _ = try PipelineSample(wire: p.body)
                if !s.supportsPause { s.supportsMiddle = PipelineSample.supportsMiddleButton(reply: p.id) }
                if s.supportsPause, s.trackpadPlatform == nil, TrackpadContacts.available,
                   let platform = PipelineSample.trackpadPlatform(reply: p.id) {
                    s.trackpadPlatform = platform
                    s.pad = TrackpadTranslator(platform: platform)
                }
                s.supportsPause = true
            case .cursor:
                guard s.supportsPause, s.token == p.id, !s.paused else { return nil }
                s.cursor = try CursorSample(wire: p.body)
            case .grant, .pausedGrant:
                guard p.kind == .grant || s.supportsPause else { throw Fault.unsupported }
                let token = try reader.read(UInt64.self)
                let geo = try reader.read(UInt64.self)
                guard s.token == 0, token > 0, geo == s.generation else { throw Fault.stale }
                s.edition &+= 1
                s.token = token
                s.paused = p.kind == .pausedGrant
                s.cursor = nil
                s.motion = MotionTotal()
                s.wheel = MotionTotal()
            case .challenge:
                guard s.token != 0 else { return nil }
                return try Packet(.heartbeat, session: session, id: p.id, body: p.body)
            case .revoke:
                if try reader.read(UInt64.self) == s.token { s.token = 0; s.cursor = nil; s.pad?.reset() }
            default: throw Fault.unauthorized
            }
            return nil
        }
        if let reply, !transmit(reply) { throw Fault.closed }
    }
    /// Only effects produced by the shared recognizer or named shortcuts
    /// enter the ordered input stream. The mapper owns any held edges until
    /// the matching lift or cancellation, scoped to this lease.
    @discardableResult public func trackpad(_ payload: Data, expected: Lease) -> Bool {
        guard trackpadPlatform != nil, lease == expected else { return false }
        return deliver([.trackpad(payload)], under: expected)
    }
    @discardableResult public func submit(_ action: RemoteAction) -> Bool {
        if case .button(.middle, _) = action, !supportsMiddleButton { return false }
        return transmitAction { _ in action }
    }
    /// A desktop click is bound to one grant and geometry, even if a revoke
    /// and re-grant arrive between the move and button transitions. A partial
    /// send tells the caller to close the session and release the host ledger.
    public func primaryClick(at target: ContentPoint) -> Bool {
        let snapshot = state.snapshot
        guard snapshot.available, !snapshot.paused, snapshot.token != 0, target.generation == snapshot.generation else { return false }
        for action: RemoteAction in [.absolute(target), .button(.primary, true), .button(.primary, false)] {
            let sent = transmitAction { s in
                guard s.edition == snapshot.edition, s.token == snapshot.token,
                    s.generation == target.generation else { return nil }
                return action
            }
            guard sent else { return false }
        }
        return true
    }
    /// A chord cannot continue under a new grant if the host revokes and
    /// reapproves while its transitions are in flight. Abort a partial send
    /// with a release so a successful down never depends on a later tap.
    @discardableResult public func sequence(_ actions: [RemoteAction], expected: Lease? = nil) -> Bool {
        guard (1...10).contains(actions.count), let live = lease, expected == nil || expected == live else { return false }
        if !supportsMiddleButton && actions.contains(where: { if case .button(.middle, _) = $0 { true } else { false } }) {
            return false
        }
        return deliver(actions, under: live)
    }

    /// Only a validated composition can exceed the ordinary chord limit. Pin
    /// the lease before parsing so even an interrupted parse cannot cross grants.
    @discardableResult public func compose(_ text: String, expected: Lease? = nil) -> Bool {
        guard let live = lease, expected == nil || expected == live,
            let actions = try? PhoneTyping.compose(text), (1...64).contains(actions.count)
        else { return false }
        return deliver(actions, under: live)
    }
    private func deliver(_ actions: [RemoteAction], under original: Lease) -> Bool {
        for action in actions {
            guard
                transmitAction({ current in
                    guard lease(current) == original else { return nil }
                    return action
                })
            else {
                let release = state.withLock { s -> Bool in
                    guard lease(s) == original else { return false }
                    s.token = 0
                    s.pad?.reset()
                    return true
                }
                if release, let packet = try? Packet(.release, session: session, id: nonce()) { _ = transmit(packet) }
                return false
            }
        }
        return true
    }
    private func transmitAction(_ prepare: (inout State) -> RemoteAction?) -> Bool {
        let now = Mono.ns
        let message = state.withLock { s -> Packet? in
            guard s.available, !s.paused, s.token != 0, s.event < UInt64.max, let action = prepare(&s) else { return nil }
            if case .trackpad(let data) = action {
                guard let mapper = s.pad, mapper.validate(data) else { return nil }
            }
            s.event += 1
            return try? action.message(session: session, grant: s.token, geometry: s.generation, event: s.event)
        }
        guard let message else { return false }
        trace.mark(.i1, event: message.id, at: now)
        trace.mark(.i2, event: message.id)
        return transmit(message)
    }
    public func delta(x: Double, y: Double, scroll: Bool = false, expected: Lease? = nil) {
        guard x.isFinite, y.isFinite, abs(x) <= 16384, abs(y) <= 16384 else { return }
        // Accumulation, generation, grant token and event ID must all come from the same snapshot.
        _ = transmitAction { s in
            guard expected == nil || lease(s) == expected else { return nil }
            if scroll { return s.wheel.add(dx: x, dy: y, scroll: true) }
            return s.motion.add(dx: x, dy: y, scroll: false)
        }
    }
    /// Clear all sender state immediately. Receiver.stop transmits a final release before shutdown.
    public func invalidate() {
        state.withLock {
            $0.token = 0
            $0.cursor = nil
            $0.pad?.reset()
            $0.available = false
        }
    }
}
