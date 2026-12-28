#if os(macOS)
import Foundation
import HostCore
import ClientCore
import InputCore
import TransportCore
import MediaCore
import SharedProtocol

/// Isolated loopback fixture. The injector can only record in memory.
/// Event patches are decoded solely on this generated test source.
public func traceForTests() throws -> Trace { try Trace(retain: 20000) }
public final class InteractiveLab {
    private let host: Publisher, source: SyntheticFrameSource
    public let trace: Trace
    public let client: Receiver
    private let remote: RemoteController, authority: InputAuthority
    private let mock = MockInputInjector()
    private let view = DispatchSemaphore(value: 0), granted = DispatchSemaphore(value: 0)
    private let release = DispatchSemaphore(value: 0), hit = DispatchSemaphore(value: 0)
    private let last = Locked<UInt64>(0)
    private let remoteClosed = DispatchSemaphore(value: 0)
    public func finalEncoderReadback() throws -> EncoderReadback { try host.finalEncoderReadback() }
    public init(trace: Trace, options: Set<String> = []) throws {
        self.trace = trace
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(preset: options.contains("--low-latency") ? .h264LowLatency : .h264Realtime)
        let tuning = EncoderTuning(
            zeroDelay: options.contains("--zero-delay"), prioritizeSpeed: options.contains("--speed"))
        source = try SyntheticFrameSource(spec, trace: trace, onChange: options.contains("--on-change"))
        host = try Publisher(
            source: source, spec: spec, lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: trace,
            tuning: tuning)
        let port = Locked<UInt16?>(nil)
        let ready = DispatchSemaphore(value: 0)
        host.onListening = { p in
            port.withLock { $0 = p }
            ready.signal()
        }
        host.start()
        guard ready.wait(timeout: .now() + 4) == .success, let number = port.snapshot else { throw Fault.timeout }
        let receiver = try Receiver(
            host: "127.0.0.1", port: number, identity: b, peer: a.pin, trace: trace, offersInput: true,
            frameEvent: Fidelity.verifiedEvent)
        client = receiver
        remote = RemoteController(session: receiver.session, trace: trace) { [weak receiver] p in
            receiver?.send(p.kind, id: p.id, body: p.body) ?? false
        }
        authority = try InputAuthority(
            session: receiver.session, geometry: host.geometry.generation, injector: mock, trace: trace)
        host.onControl = { [weak self] p in
            guard let self else { return }
            if self.authority.receive(p, now: Mono.ns, permitted: true), p.kind == .input || p.kind == .motion {
                self.source.input(eventID: p.id)
            }
            if p.kind == .release { self.release.signal() }
        }
        host.onStop = { [weak self] _ in
            self?.authority.revoke(.disconnect, terminal: true)
            self?.release.signal()
        }
        host.onTick = { [weak self] now in
            guard let self else { return }
            if let p = self.authority.tick(now: now, localConsent: true, permitted: true) {
                try? self.host.send(p.kind, id: p.id, body: p.body)
            }
        }
        receiver.onControl = { [weak self] p in
            try self?.remote.receive(p)
            if p.kind == .grant { self?.granted.signal() }
        }
        receiver.onView = { [weak self] geo in
            self?.remote.setGeometry(geo.generation)
            self?.view.signal()
        }
        receiver.onFrame = { [weak self] f in
            guard let self, let id = f.eventID else { return }
            let fresh = self.last.withLock { v in
                if id > v {
                    v = id
                    return true
                }
                return false
            }
            if fresh { self.hit.signal() }
        }
        receiver.onStop = { [weak self] _ in
            self?.remote.invalidate()
            self?.remoteClosed.signal()
        }
    }
    /// A separate visible-window diagnostic. Keep all cold callbacks in the
    /// trace. Wait only on the lab worker, before granting mock control.
    static func pictureReady(_ trace: Trace, by deadline: UInt64) -> Bool {
        while trace.total(.f11) == 0 {
            guard Mono.ns < deadline, !trace.failed else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return !trace.failed
    }
    public func exercise(
        events: Int, drainDisplay: Bool = false, revokeDevice: Bool = false,
        afterFirstFrame: Bool = false
    ) throws {
        client.start()
        guard (2...10000).contains(events), view.wait(timeout: .now() + 6) == .success else {
            throw CheckError("viewer startup")
        }
        try require(
            !remote.submit(.key(4, true)) && !client.send(.grant, id: 1, body: words(9, 8)), "unauthorized endpoint")
        let fake = try RemoteAction.key(4, true).message(
            session: client.session, grant: nonce(), geometry: host.geometry.generation, event: 1)
        try require(client.send(.input, id: 1, body: fake.body), "view only probe")
        Thread.sleep(forTimeInterval: 0.08)
        try require(mock.events.isEmpty && host.acceptsInput, "rejected input before owner grant")
        if afterFirstFrame {
            try require(
                drainDisplay && Self.pictureReady(trace, by: Mono.ns + 2_000_000_000),
                "no initial F11 before the interactive trial")
        }
        let grant = try authority.enableLocally(now: Mono.ns, permitted: true)
        try host.send(.grant, id: grant.id, body: grant.body)
        guard granted.wait(timeout: .now() + 3) == .success else { throw CheckError("grant not received") }
        // Repeat an input only after the previous tag was decoded. No implicit matching on the next frame.
        for i in 1...events {
            guard remote.submit(.key(4, i % 2 == 1)), hit.wait(timeout: .now() + 2) == .success, last.snapshot == i
            else { throw CheckError("missing synthetic event \(i)") }
            Thread.sleep(forTimeInterval: 0.003 + Double((i * 7) % 13) / 1000)
        }
        if drainDisplay { Thread.sleep(forTimeInterval: 0.125) }
        if events % 2 == 0 { try require(remote.submit(.button(.primary, true)), "hold for disconnect") }
        let until = Mono.ns + 1_000_000_000
        while authority.held == 0 && Mono.ns < until { Thread.sleep(forTimeInterval: 0.001) }
        try require(authority.held == 1, "held before release")
        if revokeDevice {
            let before = trace.total(.i4)
            let stop = Mono.ns
            host.stop(.unauthorized)
            let elapsed = Mono.ns - stop
            try require(
                authority.held == 0 && authority.permission == .viewOnly && host.pending == 0,
                "revocation must close the ledger synchronously")
            try mustReject("revoked identity cannot send") { try host.send(.grant, id: nonce(), body: grant.body) }
            try require(remoteClosed.wait(timeout: .now() + 2) == .success, "revoked viewer not disconnected")
            try require(
                !client.active && !remote.submit(.key(5, true)) && trace.total(.i4) == before,
                "post-revocation injection")
            print(
                "Device cutoff returned in \(String(format:"%.3f",Double(elapsed)/1e6)) ms, ledger and send gate closed"
            )
        } else {
            remote.invalidate()
            client.stop()
        }
        try require(
            release.wait(timeout: .now() + 2) == .success && authority.held == 0 && authority.permission == .viewOnly,
            "mobile cutoff")
        host.stop()
        host.waitForEncoder()
        try require(trace.total(.i4) >= events && trace.total(.f9) >= events, "stage counts")
        if !trace.samples.isEmpty { try verifyMarkers(trace.samples, expected: events) }
        try trace.flush()
        print("Mock interaction over QUIC: \(events)/\(events) decoded event tags, 0 held after stop")
    }
    private func verifyMarkers(_ samples: [Sample], expected: Int) throws {
        var sourceTimes = [UInt64: UInt64]()
        var applied = [UInt64: UInt64]()
        var seen = Set<UInt64>()
        for sample in samples {
            if sample.stage == .i4, let event = sample.event { applied[event] = sample.ns }
            if sample.stage == .f1, let frame = sample.frame { sourceTimes[frame] = sample.ns }
            if sample.stage == .f9, let event = sample.event, let frame = sample.frame, event <= UInt64(expected) {
                guard let start = applied[event], let generated = sourceTimes[frame], start <= generated,
                    generated <= sample.ns
                else {
                    throw CheckError("marker timestamp outside the applied-input and decode interval")
                }
                seen.insert(event)
            }
        }
        try require(seen.count == expected, "missing retained synthetic marker")
    }
    deinit {
        client.stop()
        host.stop()
    }
}
#endif
