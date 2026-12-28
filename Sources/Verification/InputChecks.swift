import Foundation
import InputCore
import SharedProtocol

public final class MockInputInjector: InputInjector {
    public private(set) var events = [Injection]()
    public var refuse = false
    public init() {}
    public func apply(_ action: Injection) -> Bool {
        events.append(action)
        return !refuse
    }
}
public enum InputChecks {
    public static func desktopClick() throws {
        let injector = MockInputInjector()
        let trace = try Trace()
        let host = try InputAuthority(session: 5, geometry: 12, injector: injector, trace: trace)
        let gate = Locked(0)
        let remote = RemoteController(session: 5, trace: trace) { packet in
            if gate.snapshot != 0 && packet.id == gate.snapshot { return false }
            return host.receive(packet, now: Mono.ns, permitted: true)
        }
        let point = try ContentPoint(x: 0.375, y: 0.5, generation: 12)
        let stale = try ContentPoint(x: 0.375, y: 0.5, generation: 11)
        remote.setGeometry(12)
        try require(!remote.primaryClick(at: point) && injector.events.isEmpty, "click without local approval")
        try remote.receive(host.enableLocally(now: Mono.ns, permitted: true))
        try require(!remote.primaryClick(at: stale) && injector.events.isEmpty, "stale viewport click")
        try require(
            remote.primaryClick(at: point) && host.held == 0
                && injector.events == [.absolute(point), .button(.primary, true), .button(.primary, false)],
            "click order")
        gate.withLock { $0 = 6 }
        try require(!remote.primaryClick(at: point) && host.held == 1, "button release failure was hidden")
        remote.invalidate()
        host.revoke(.disconnect, terminal: true)
        try require(
            !remote.primaryClick(at: point) && host.held == 0 && injector.events.last == .button(.primary, false),
            "partial desktop click did not release")
    }
    public static func run() throws {
        let recorder = MockInputInjector()
        let trace = try Trace(retain: 20000)
        let phrase = String(repeating: "a", count: 15) + "😀" + "输入" + "café"
        let units = RemoteAction.textChunks(phrase)
        try require(
            units.count == 2 && units[0].count == 15 && units.flatMap { $0 } == Array(phrase.utf16),
            "bounded Unicode chunks preserve surrogate pairs")
        try require(!RemoteAction.validUSB(57), "no persistent caps-lock toggles")
        let authority = try InputAuthority(session: 5, geometry: 12, injector: recorder, trace: trace)
        let t: UInt64 = 1_000_000_000
        let fake = try RemoteAction.key(4, true).message(session: 5, grant: 1, geometry: 12, event: 1)
        try require(!authority.receive(fake, now: t, permitted: true) && recorder.events.isEmpty, "view only")
        try mustReject("local permission off") { _ = try authority.enableLocally(now: t, permitted: false) }
        let forged = try Packet(.grant, session: 5, id: 2, body: words(1, 12))
        try require(
            !authority.receive(forged, now: t, permitted: true) && !Kind.grant.fromClient, "remote self-authorization")
        let grant = try authority.enableLocally(now: t, permitted: true)
        var r = Reader(grant.body)
        let token = try r.read(UInt64.self)
        let stale = try RemoteAction.key(4, true).message(session: 5, grant: token, geometry: 11, event: 1)
        let other = try RemoteAction.key(4, true).message(session: 4, grant: token, geometry: 12, event: 1)
        for packet in [forged, fake, stale, other] {
            try require(!authority.receive(packet, now: t, permitted: true), "stale packet")
        }
        var bad = Bytes()
        bad.put(token)
        bad.put(UInt64(12))
        bad.u8(4)
        bad.put(UInt32(1_000_001))
        bad.put(UInt32(20))
        let off = try Packet(.motion, session: 5, id: 3, body: bad.data)
        try require(!authority.receive(off, now: t, permitted: true) && recorder.events.isEmpty, "off-display pointer")
        let valid = try RemoteAction.button(.primary, true).message(session: 5, grant: token, geometry: 12, event: 4)
        try require(
            authority.receive(valid, now: t, permitted: true) && !authority.receive(valid, now: t, permitted: true),
            "exactly once")
        let late = try RemoteAction.key(5, true).message(session: 5, grant: token, geometry: 12, event: 5)
        try require(
            !authority.receive(late, now: t + InputAuthority.ttl, permitted: true) && authority.held == 0
                && recorder.events.last == .button(.primary, false), "expiry boundary")
        try require(
            authority.tick(now: t + InputAuthority.ttl, localConsent: true, permitted: true) == nil, "cannot revive")
        let reasons: [Cutoff] = [
            .disconnect, .expired, .permission, .locked, .sleep, .userSwitch, .stop, .deviceRemoved, .background,
            .geometry,
        ]
        let cycles = 120 * reasons.count
        for i in 0..<cycles {
            let device = MockInputInjector()
            let owner = try InputAuthority(session: 10, geometry: 50, injector: device, trace: trace)
            let client = RemoteController(session: 10, trace: trace) { p in
                owner.receive(p, now: t + 1, permitted: true)
            }
            client.setGeometry(50)
            try client.receive(owner.enableLocally(now: t, permitted: true))
            for cmd: RemoteAction in [
                .key(225, true), .key(4, true), .button(.primary, true), .button(.secondary, true),
            ] {
                try require(client.submit(cmd), "held action")
            }
            try require(owner.held == 4, "ledger")
            let reason = reasons[i % reasons.count]
            switch reason {
            case .expired: _ = owner.tick(now: t + InputAuthority.ttl, localConsent: true, permitted: true)
            case .permission: _ = owner.tick(now: t + 10, localConsent: true, permitted: false)
            case .background: _ = owner.receive(try Packet(.release, session: 10, id: 1), now: t + 1, permitted: true)
            default: owner.revoke(reason, terminal: true)
            }
            try require(
                owner.held == 0 && owner.lastCutoff == reason && !client.submit(.key(6, true))
                    && owner.releaseFailures == 0, "cutoff \(reason)")
            let releases = device.events.prefix(4).reversed().compactMap(\.release)
            try require(releases == Array(device.events.dropFirst(4)), "all releases in reverse order")
            owner.revoke(.stop, terminal: true)
            try require(device.events.count == 8, "idempotent cutoff")
            try mustReject("regrant after disconnect") { _ = try owner.enableLocally(now: t + 100, permitted: true) }
        }
        try heartbeat(trace: trace, time: t)
        try movement(trace: trace, time: t)
        try hardDeadline(trace: trace, time: t)
        try failedReleases(trace: trace, time: t)
        print(
            "\(cycles) cutoffs, \(cycles * 4) releases, 0 held. Stale, forged, expired, duplicate, fractional motion and heartbeat checks passed."
        )
    }
    private static func heartbeat(trace: Trace, time: UInt64) throws {
        let device = MockInputInjector()
        let host = try InputAuthority(session: 1, geometry: 2, injector: device, trace: trace)
        let packets = Locked([Packet]())
        let client = RemoteController(session: 1, trace: trace) { p in
            packets.withLock { $0.append(p) }
            return true
        }
        client.setGeometry(2)
        try client.receive(host.enableLocally(now: time, permitted: true))
        for j in 1...8 {
            let now = time + UInt64(j) * InputAuthority.interval
            guard let challenge = host.tick(now: now, localConsent: true, permitted: true) else { throw Fault.state }
            try client.receive(challenge)
            guard let reply = packets.snapshot.last else { throw Fault.state }
            try require(
                host.receive(reply, now: now + 1, permitted: true)
                    && !host.receive(reply, now: now + 2, permitted: true), "single use challenge")
            _ = host.tick(now: now + 10, localConsent: true, permitted: true)
        }
        try require(host.permission == .interactive, "local renewal")
        _ = host.tick(now: time + 2_000_000_020, localConsent: false, permitted: true)
        try require(host.permission == .viewOnly, "consent off")
        client.invalidate()
        try require(!client.submit(.button(.primary, true)), "inactive client")
        let g = try host.enableLocally(now: time, permitted: true)
        var r = Reader(g.body)
        let token = try r.read(UInt64.self)
        for i in 1...10 {
            let action = try RemoteAction.relative(Int64(i), 0).message(
                session: 1, grant: token, geometry: 2, event: UInt64(i))
            let accepted = host.receive(action, now: time + UInt64(i) * 100_000_000, permitted: true)
            try require(accepted == (i < 10), "input never renews")
        }
    }
    private static func hardDeadline(trace: Trace, time: UInt64) throws {
        let sink = MockInputInjector()
        let host = try InputAuthority(session: 3, geometry: 1, injector: sink, trace: trace)
        let grant = try host.enableLocally(now: time, permitted: true)
        var r = Reader(grant.body)
        let token = try r.read(UInt64.self)
        let held = try RemoteAction.key(225, true).message(session: 3, grant: token, geometry: 1, event: 1)
        try require(host.receive(held, now: time, permitted: true), "hold until lease cap")
        for i in 0..<1200 {
            let issued = time + UInt64(i) * InputAuthority.interval
            guard let challenge = host.tick(now: issued, localConsent: true, permitted: true) else { throw Fault.state }
            let echo = try Packet(.heartbeat, session: 3, id: challenge.id, body: challenge.body)
            let incorrect = try Packet(.heartbeat, session: 3, id: challenge.id, body: words(0))
            try require(!host.receive(incorrect, now: issued + 1, permitted: true), "wrong challenge")
            try require(host.receive(echo, now: issued + 2, permitted: true), "valid challenge")
            _ = host.tick(now: issued + 10, localConsent: true, permitted: true)
        }
        let end = time + 300_000_000_000
        try require(host.permission == .interactive && host.held == 1, "lease until five minutes")
        _ = host.tick(now: end, localConsent: true, permitted: true)
        try require(
            host.held == 0 && host.permission == .viewOnly && host.lastCutoff == .expired,
            "hard limit survives 1200 valid replies")
        _ = try host.enableLocally(now: end + 1, permitted: true)
        try require(!host.receive(held, now: end + 2, permitted: true), "old token after new local consent")
        host.revoke(.stop, terminal: true)
    }
    private static func failedReleases(trace: Trace, time: UInt64) throws {
        let device = MockInputInjector()
        let host = try InputAuthority(session: 7, geometry: 3, injector: device, trace: trace)
        let controller = RemoteController(session: 7, trace: trace) { p in
            host.receive(p, now: time + 20, permitted: true)
        }
        controller.setGeometry(3)
        try controller.receive(host.enableLocally(now: time, permitted: true))
        try require(
            controller.submit(.key(224, true)) && controller.submit(.button(.secondary, true)), "initial held controls")
        try require(!controller.submit(.text("x")), "no text commit during a hold")
        device.refuse = true
        try require(!controller.submit(.relative(64, 64)), "adapter failure")
        try require(
            host.permission == .viewOnly && host.held == 0 && host.releaseFailures == 2,
            "record failed releases and invalidate")
        try require(device.events.suffix(2) == [.button(.secondary, false), .key(224, false)], "attempt all releases")
        device.refuse = false
        try require(!controller.submit(.key(4, true)), "no implicit regrant")
    }
    private static func movement(trace: Trace, time: UInt64) throws {
        let recorder = MockInputInjector()
        let store = Locked([Packet]())
        let host = try InputAuthority(session: 7, geometry: 9, injector: recorder, trace: trace)
        let client = RemoteController(session: 7, trace: trace) { p in
            store.withLock { $0.append(p) }
            return true
        }
        client.setGeometry(9)
        try client.receive(host.enableLocally(now: time, permitted: true))
        client.delta(x: 3, y: 2)
        client.delta(x: 12, y: -9)
        client.delta(x: 17, y: 14, scroll: true)
        client.delta(x: 1, y: -1, scroll: true)
        client.submit(.text("中英 abc"))
        let packets = store.snapshot
        for i in [1, 3, 4] {
            try require(host.receive(packets[i], now: time + 10, permitted: true), "reconciled movement")
        }
        try require(!host.receive(packets[0], now: time + 20, permitted: true), "late movement")
        try require(recorder.events == [.move(15, -7), .scroll(18, 13), .text("中英 abc")], "no cumulative drift")
        store.withLock { $0.removeAll() }
        client.delta(x: .infinity, y: 0)
        client.delta(x: 0, y: .nan, scroll: true)
        client.delta(x: 20_000, y: 0)
        try require(store.snapshot.isEmpty, "reject invalid motion")
        for _ in 0..<1024 {
            client.delta(x: 1.0 / 1024, y: -2.0 / 1024)
            client.delta(x: -3.0 / 1024, y: 4.0 / 1024, scroll: true)
        }
        var final = [UInt8: Packet]()
        for p in store.snapshot {
            let action = p.body[p.body.startIndex + 16]
            final[action] = p
        }
        // Keep just the latest packet for each channel, in their original order.
        let survivors = final.values.sorted { $0.id < $1.id }
        try require(survivors.count == 2, "two motion channels")
        for packet in survivors {
            try require(host.receive(packet, now: time + 30, permitted: true), "fractional displacement")
        }
        let last = recorder.events.suffix(2)
        try require(last.contains(.move(1, -2)) && last.contains(.scroll(-3, 4)), "fractional motion must not drift")
        host.revoke(.local)
        client.setGeometry(9)
        try client.receive(host.enableLocally(now: time + 40, permitted: true))
        client.delta(x: 0.5, y: -0.25)
        guard let fresh = store.snapshot.last else { throw Fault.missing }
        try require(
            host.receive(fresh, now: time + 41, permitted: true) && recorder.events.last == .move(0.5, -0.25),
            "new grant resets motion and fractional remainder")
        try require(
            !client.submit(.text("\u{0000}")) && !client.submit(.text(String(repeating: "x", count: 1025))),
            "reject control and oversize text")
    }
}
