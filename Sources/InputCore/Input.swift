import Foundation
import SharedProtocol

public enum ButtonID: UInt8, Hashable {
    case primary = 1
    case secondary = 2
    case middle = 3
    public var ledgerCode: Int32 { -Int32(rawValue) }
}
public enum RemoteAction: Equatable {
    case key(UInt16, Bool)
    case button(ButtonID, Bool)
    case text(String)
    case absolute(ContentPoint)
    case relative(Int64, Int64)
    case scroll(Int64, Int64)
    case trackpad(Data)

    public var kind: Kind {
        switch self {
        case .absolute, .relative, .scroll: return .motion
        default: return .input
        }
    }
    public static func validUSB(_ code: UInt16) -> Bool {
        ((4...69).contains(code) && code != 57) || (73...82).contains(code) || (224...231).contains(code)
    }
    public static func validText(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 1024
            && !text.unicodeScalars.contains { $0.value < 32 || (127...159).contains($0.value) }
    }
    public func message(session: UInt64, grant: UInt64, geometry: UInt64, event: UInt64) throws -> Packet {
        guard grant > 0, geometry > 0 else { throw Fault.stale }
        var b = Bytes()
        b.put(grant)
        b.put(geometry)
        switch self {
        case .trackpad(let data):
            guard (3...13).contains(data.count), data.starts(with: [7, 1]) else { throw Fault.malformed }
            b.append(data)
        case .key(let key, let down):
            guard Self.validUSB(key) else { throw Fault.unsupported }
            b.u8(1)
            b.put(key)
            b.bit(down)
        case .button(let button, let down):
            b.u8(2)
            b.u8(button.rawValue)
            b.bit(down)
        case .text(let value):
            guard Self.validText(value) else { throw Fault.bounds }
            b.u8(3)
            b.put(UInt16(value.utf8.count))
            b.append(Data(value.utf8))
        case .absolute(let p):
            guard p.generation == geometry else { throw Fault.stale }
            b.u8(4)
            b.put(UInt32((p.x * 1_000_000).rounded()))
            b.put(UInt32((p.y * 1_000_000).rounded()))
        case .relative(let x, let y), .scroll(let x, let y):
            if case .relative = self { b.u8(5) } else { b.u8(6) }
            b.put(x)
            b.put(y)
        }
        return try Packet(kind, session: session, id: event, body: b.data)
    }
    public static func unpack(_ p: Packet, grant: UInt64, geometry: UInt64) throws -> Self {
        var r = Reader(p.body)
        guard try r.read(UInt64.self) == grant, try r.read(UInt64.self) == geometry else { throw Fault.stale }
        let action: Self
        switch try r.read(UInt8.self) {
        case 1:
            let code = try r.read(UInt16.self)
            guard validUSB(code) else { throw Fault.unsupported }
            action = .key(code, try r.bit())
        case 2:
            guard let button = try ButtonID(rawValue: r.read(UInt8.self)) else { throw Fault.bounds }
            action = .button(button, try r.bit())
        case 3:
            let length = Int(try r.read(UInt16.self))
            guard length <= 1024, let string = String(data: try r.take(length), encoding: .utf8), validText(string)
            else { throw Fault.bounds }
            action = .text(string)
        case 4:
            let x = Double(try r.read(UInt32.self)) / 1_000_000
            let y = Double(try r.read(UInt32.self)) / 1_000_000
            action = .absolute(try ContentPoint(x: x, y: y, generation: geometry))
        case 5: action = .relative(try r.read(Int64.self), try r.read(Int64.self))
        case 6: action = .scroll(try r.read(Int64.self), try r.read(Int64.self))
        case 7:
            guard (19...29).contains(p.body.count) else { throw Fault.bounds }
            let data = Data([7]) + (try r.take(p.body.count - 17))
            guard data.starts(with: [7, 1]) else { throw Fault.unsupported }
            action = .trackpad(data)
        default: throw Fault.malformed
        }
        try r.end()
        guard action.kind == p.kind else { throw Fault.unauthorized }
        return action
    }
}

public enum Injection: Equatable {
    case key(UInt16, Bool)
    case button(ButtonID, Bool)
    case text(String)
    case absolute(ContentPoint)
    case move(Double, Double)
    case scroll(Double, Double)
    case notificationCenter
    case appZoom(increase: Bool)
    public var isPress: Bool {
        switch self {
        case .key(_, true), .button(_, true): return true
        default: return false
        }
    }
    public var release: Injection? {
        switch self {
        case .key(let code, _): return .key(code, false)
        case .button(let b, _): return .button(b, false)
        default: return nil
        }
    }
}
public protocol InputInjector: AnyObject {
    /// Called serially. A false result fails the grant closed and attempts all pending releases.
    func apply(_ action: Injection) -> Bool
    /// Longer operations must not outlive the lease under which they started.
    func apply(_ action: Injection, until deadline: UInt64) -> Bool
    func cursor(through: UInt32) -> CursorSample?
}
extension InputInjector {
    public func cursor(through: UInt32) -> CursorSample? { nil }
    public func apply(_ action: Injection, until deadline: UInt64) -> Bool { apply(action) }
}

private struct Totals {
    var motion: (Int64, Int64) = (0, 0), wheel: (Int64, Int64) = (0, 0)
    mutating func reconcile(x: Int64, y: Int64, wheel isWheel: Bool) throws -> Injection {
        let limit: Int64 = 1 << 42
        guard (-limit...limit).contains(x), (-limit...limit).contains(y) else { throw Fault.bounds }
        let last = isWheel ? wheel : motion
        let dx = x - last.0
        let dy = y - last.1
        guard abs(dx) <= 1_048_576, abs(dy) <= 1_048_576 else { throw Fault.bounds }
        if isWheel { wheel = (x, y) } else { motion = (x, y) }
        return isWheel ? .scroll(Double(dx) / 64, Double(dy) / 64) : .move(Double(dx) / 64, Double(dy) / 64)
    }
}

public typealias Cutoff = SessionCutoff
public final class InputAuthority: @unchecked Sendable {
    private struct Lease {
        var grant: UInt64 = 0, lastID: UInt64 = 0, expires: UInt64 = 0, limit: UInt64 = 0
        var held = [Injection](), totals = Totals()
        var pad: TrackpadTranslator?
        var gestureActive = false
        var challenge: UInt64 = 0, issued: UInt64 = 0, acknowledged: UInt64 = 0
        var active = true, paused = false
        var releaseFailures = 0
        var cutoff: Cutoff?
    }
    private let state = Locked(Lease())
    private let injector: InputInjector, trace: Trace
    public let session: UInt64, geometry: UInt64
    public static let ttl: UInt64 = 1_000_000_000, interval: UInt64 = 250_000_000
    public init(session: UInt64, geometry: UInt64, injector: InputInjector, trace: Trace) throws {
        guard session > 0, geometry > 0 else { throw Fault.bounds }
        self.session = session
        self.geometry = geometry
        self.injector = injector
        self.trace = trace
    }
    public var held: Int { state.withLock { $0.held.count } }
    public var hostInteractiveAuthorized: Bool { state.withLock { $0.grant != 0 } }
    public var viewerInputEnabled: Bool { state.withLock { $0.grant != 0 && !$0.paused } }
    public var permission: Permission { viewerInputEnabled ? .interactive : .viewOnly }
    public func cursor(now: UInt64) -> CursorSample? {
        state.withLock { s in
            guard !s.paused, s.grant != 0, s.active, now < min(s.expires, s.limit) else { return nil }
            return injector.cursor(through: UInt32(clamping: s.lastID))
        }
    }
    public var lastCutoff: Cutoff? { state.withLock { $0.cutoff } }
    public var releaseFailures: Int { state.withLock { $0.releaseFailures } }
    /// The macOS owner's physical control is the only production caller. Never reached by packet decoding.
    public func enableLocally(now: UInt64, permitted: Bool, paused: Bool = false) throws -> Packet {
        try state.withLock { s in
            guard permitted, s.active, s.grant == 0, now > 0, now < UInt64.max - 300_000_000_000 else {
                throw Fault.unauthorized
            }
            s.grant = nonce()
            s.paused = paused
            s.lastID = 0
            s.expires = now + Self.ttl
            s.limit = now + 300_000_000_000
            s.challenge = 0
            s.issued = 0
            s.acknowledged = 0
            s.totals = Totals()
            s.cutoff = nil
            return try Packet(paused ? .pausedGrant : .grant, session: session, id: nonce(), body: words(s.grant, geometry))
        }
    }
    private func cutoff(_ reason: Cutoff, _ s: inout Lease) {
        if s.grant != 0 { trace.metrics?.issue(.cutoff(reason)) }
        s.grant = 0
        s.expires = 0
        s.challenge = 0
        s.cutoff = reason
        s.paused = false
        releaseAll(&s)
    }
    private func releaseAll(_ s: inout Lease) {
        s.pad?.reset()
        s.gestureActive = false
        s.totals = Totals()
        for action in s.held.reversed() {
            guard let up = action.release else { continue }
            trace.metrics?.cleanup()
            if !injector.apply(up) {
                s.releaseFailures += 1
                trace.mark(.failure, count: 5)
            }
        }
        s.held.removeAll()
    }
    public func revoke(_ reason: Cutoff, terminal: Bool = false) {
        state.withLock { s in
            if terminal { s.active = false }
            cutoff(reason, &s)
        }
    }
    private func canAct(_ s: inout Lease, _ now: UInt64, _ allowed: Bool) -> Bool {
        guard s.active, s.grant != 0 else { return false }
        guard allowed else {
            cutoff(.permission, &s)
            return false
        }
        guard now < s.expires, now < s.limit else {
            cutoff(.expired, &s)
            return false
        }
        return true
    }
    /// A heartbeat proves reachability only. Only this independent local tick can extend a live lease.
    public func tick(now: UInt64, localConsent: Bool, permitted: Bool, continuingApproval: Bool = false) -> Packet? {
        state.withLock { s in
            guard localConsent else {
                if s.grant != 0 { cutoff(.local, &s) }
                return nil
            }
            guard canAct(&s, now, permitted) else { return nil }
            if s.acknowledged > 0, now >= s.acknowledged, now - s.acknowledged < Self.ttl {
                // A continuing attended approval removes only the five-minute
                // local cap. Each one-second grant still needs a fresh echo.
                if continuingApproval { s.limit = now &+ 300_000_000_000 }
                s.expires = min(s.limit, s.acknowledged + Self.ttl)
                s.acknowledged = 0
            }
            guard s.issued == 0 || (now >= s.issued && now - s.issued >= Self.interval) else { return nil }
            s.issued = now
            s.challenge = nonce()
            return try? Packet(.challenge, session: session, id: now, body: words(s.challenge))
        }
    }
    @discardableResult public func receive(
        _ packet: Packet, now: UInt64, permitted: Bool, after barrier: UInt32 = 0, trackpadEnabled: Bool = false
    ) -> Bool {
        guard packet.session == session else { return false }
        return state.withLock { s -> Bool in
            if packet.kind == .release {
                if s.grant != 0 { cutoff(.background, &s) }
                return false
            }
            guard [.input, .motion, .heartbeat, .viewerInput].contains(packet.kind), canAct(&s, now, permitted) else { return false }
            if packet.kind == .heartbeat {
                guard s.challenge != 0, packet.id == s.issued, now >= s.issued, now - s.issued < Self.interval,
                    packet.body == words(s.challenge)
                else { return false }
                s.acknowledged = s.issued
                s.challenge = 0
                return true
            }
            guard packet.id > s.lastID, UInt64(barrier) <= s.lastID else { return false }
            if packet.kind == .viewerInput {
                // This operation has no path to enableLocally or to a lease renewal.
                guard packet.body.count == 17, packet.body.prefix(16) == words(s.grant, geometry),
                    let enabled = packet.body.last, enabled <= 1 else { return false }
                s.lastID = packet.id
                let paused = enabled == 0
                if paused != s.paused {
                    s.paused = paused
                    releaseAll(&s)
                    if s.releaseFailures != 0 { cutoff(.failed, &s); return false }
                }
                return true
            }
            guard !s.paused else { return false }
            trace.mark(.i3, event: packet.id, at: now)
            do {
                let command = try RemoteAction.unpack(packet, grant: s.grant, geometry: geometry)
                if case .trackpad(let payload) = command {
                    guard trackpadEnabled, s.held.isEmpty || s.gestureActive else { return false }
                    if s.pad == nil { s.pad = TrackpadTranslator(platform: "macos") }
                    guard let mapper = s.pad else { return false }
                    let plan = try mapper.translate(payload)
                    s.lastID = packet.id
                    for action in plan {
                        guard post(action, &s) else {
                            // A partially posted chord must never await the next heartbeat.
                            if s.grant != 0 { cutoff(.failed, &s) }
                            return false
                        }
                    }
                    s.gestureActive = mapper.active
                } else {
                    // No array or FFI call on the pointer path. Only pointer travel
                    // may accompany a gesture, never an unrelated key or button.
                    let action: Injection
                    switch command {
                    case .absolute(let point): action = .absolute(point)
                    case .relative(let x, let y): action = try s.totals.reconcile(x: x, y: y, wheel: false)
                    default:
                        guard !s.gestureActive else { return false }
                        switch command {
                        case .key(let code, let down): action = .key(code, down)
                        case .button(let b, let down): action = .button(b, down)
                        case .text(let text):
                            guard s.held.isEmpty else { return false }
                            action = .text(text)
                        case .scroll(let x, let y): action = try s.totals.reconcile(x: x, y: y, wheel: true)
                        default: return false
                        }
                    }
                    s.lastID = packet.id
                    guard post(action, &s) else { return false }
                }
                trace.mark(.i4, event: packet.id)
                return true
            } catch { return false }
        }
    }
    private func post(_ action: Injection, _ s: inout Lease) -> Bool {
        let up = action.release
        if let up {
            let index = s.held.firstIndex { $0.release == up }
            if action.isPress {
                guard index == nil, s.held.count < 32 else { return false }
                s.held.append(action)
            } else if index == nil {
                return false
            }
        }
        guard injector.apply(action, until: min(s.expires, s.limit)) else {
            cutoff(.failed, &s)
            return false
        }
        if let up, !action.isPress { s.held.removeAll { $0.release == up } }
        return true
    }
    deinit { revoke(.stop, terminal: true) }
}

extension RemoteAction {
    /// Short commits preserve surrogate pairs and allow the adapter to recheck consent between posts.
    public static func textChunks(_ text: String) -> [[UInt16]] {
        guard validText(text) else { return [] }
        var result = [[UInt16]]()
        var chunk = [UInt16]()
        for scalar in text.unicodeScalars {
            let units = String(scalar).utf16
            if chunk.count + units.count > 16 {
                result.append(chunk)
                chunk = []
            }
            chunk.append(contentsOf: units)
        }
        if !chunk.isEmpty { result.append(chunk) }
        return result
    }
}
