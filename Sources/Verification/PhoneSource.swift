#if os(macOS)
import Foundation
import HostCore
import InputCore
import MediaCore
import SharedProtocol
import TransportCore

/// The disposable, synthetic phone runner starts view-only. The optional
/// second phase uses a mock injector only, gated by the local runner pipe.
/// No OS events, screen capture, system audio or clipboard access.
public enum PhoneSource {
    public static func run(hevc: Bool, companion: Bool = false) throws {
        guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0,
            let line = readLine(), line.utf8.count == 32
        else { throw Fault.missing }
        let viewer = try Fingerprint(line)
        let identity = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(preset: hevc ? .hevcRealtime : .h264Realtime)
        let tx = try Trace()
        let video = try SyntheticFrameSource(spec, trace: tx)
        let source: FrameSource = companion ? ToneSource(video: video) : video
        let publisher = try Publisher(
            source: source, spec: spec, lan: .loopbackOnly, port: 0,
            identity: identity, peer: viewer, trace: tx, profile: companion ? .textPriority : .balanced)
        let injector = MockInputInjector()
        let authority = Locked<InputAuthority?>(nil)
        let inputWake = Locked(false)
        if companion {
            publisher.onControl = { [weak publisher] p in
                guard let control = authority.snapshot else {
                    if p.kind != .release { throw Fault.unauthorized }
                    return
                }
                if control.receive(p, now: Mono.ns, permitted: true), p.kind == .input || p.kind == .motion {
                    let wasIdle = tx.features.local().idle
                    publisher?.noteInput()
                    if wasIdle && !tx.features.local().idle { inputWake.withLock { $0 = true } }
                }
            }
            publisher.onTick = { [weak publisher] now in
                if let p = authority.snapshot?.tick(now: now, localConsent: true, permitted: true) {
                    try? publisher?.send(p.kind, id: p.id, body: p.body)
                }
            }
        }
        let stopped = DispatchSemaphore(value: 0)
        let seen = Locked(false)
        publisher.onListening = { port in
            let pin = identity.pin.display.replacingOccurrences(of: " ", with: "")
            FileHandle.standardOutput.write(Data("\(port) \(pin)\n".utf8))
        }
        publisher.onViewing = { _ in seen.withLock { $0 = true } }
        let reason = Locked<Fault?>(nil)
        publisher.onStop = { value in
            authority.snapshot?.revoke(.disconnect, terminal: true)
            reason.withLock { $0 = value }
            stopped.signal()
        }
        publisher.start()
        defer { publisher.stop() }
        if companion {
            guard readLine() == "exercise-mock", publisher.acceptsInput,
                publisher.negotiated.contains([.audioOpusV1, .idlePowerSaveV1, .staticTextRefineV1]),
                tx.total(.i4) == 0, tx.total(.encoded) >= 120
            else { throw Fault.unauthorized }
            let control = try InputAuthority(
                session: publisher.session, geometry: publisher.geometry.generation,
                injector: injector, trace: tx)
            let grant = try control.enableLocally(now: Mono.ns, permitted: true)
            try publisher.send(grant.kind, id: grant.id, body: grant.body)
            authority.withLock { $0 = control }
            video.freeze(true)
        }
        guard stopped.wait(timeout: .now() + 120) == .success else { throw Fault.timeout }
        publisher.waitForEncoder()
        let encoded = tx.total(.encoded)
        try require(
            seen.snapshot && publisher.acceptsInput == companion && publisher.pending == 0 && publisher.hardware == true
                && encoded >= 120 && encoded <= tx.total(.captured),
            "incomplete phone source (encoded \(encoded), viewing \(seen.snapshot), cutoff \(reason.snapshot?.rawValue ?? "none"))"
        )
        guard companion, let control = authority.snapshot else {
            print("Encoded \(encoded) frames without granting input")
            return
        }
        let expected: [Injection] = [
            .key(224, true), .key(6, true), .key(6, false), .key(224, false),
            .key(40, true), .key(40, false), .text("pwd"),
            .key(82, true), .key(82, false), .key(227, true), .key(227, false),
        ]
        let stats = tx.features.local()
        try require(
            injector.events == expected && control.held == 0 && control.releaseFailures == 0,
            "fixture actions or cleanup")
        try require(
            stats.refinements == 1 && stats.idleKbps == 0 && inputWake.snapshot
                && stats.encoded >= 100 && tx.total(.f4) == encoded + 1, "fixture features")
        print("Encoded \(tx.total(.f4)) frames with 1 refinement, \(stats.encoded) Opus packets and 0 held keys")
    }
}
#endif
