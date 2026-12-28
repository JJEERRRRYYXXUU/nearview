#if os(macOS)
import Foundation
import HostCore
import InputCore
import MediaCore
import SharedProtocol
import TransportCore

/// A disposable, attended synthetic source. The two public pins are exchanged
/// through a paired device by the test driver, never discovered over the LAN.
/// There is no capture, control of the Mac, persistent trust or reconnect loop.
public enum WiFiSource {
    private final class Sink: InputInjector {
        func apply(_ action: Injection) -> Bool {
            if case .button(.primary, _) = action { return true }
            return false
        }
    }
    private struct Snapshot: Encodable {
        let ns, rss: UInt64
        let pending, thermal, rate: Int
        let transfer: QUICLink.Transfer?
    }
    private struct Summary: Encodable {
        let origin: UInt64
        let readback: EncoderReadback
        let samples: [Snapshot]
        let authenticated, abrupt: Bool
        let heldBefore, heldAfter, failedReleases, pending, drops: Int
        let transfer: QUICLink.Transfer?
        let stop: String
    }
    public static func run() throws {
        guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0, SessionGuard.onConsole,
            let line = readLine(), line.utf8.count < 96
        else { throw Fault.unauthorized }
        let parts = line.split(separator: " ").map(String.init)
        guard parts.count == 4, let lan = LAN.interfaces().first(where: { $0.address == parts[0] }),
            !lan.loopback, parts[1].utf8.count == 32, let preset = MediaPreset(rawValue: parts[2]),
            !preset.lowLatency, ["check", "measure", "endurance", "stop", "background"].contains(parts[3])
        else { throw Fault.bounds }
        let viewer = try Fingerprint(parts[1])
        let kind = parts[3]
        let interaction = kind == "measure" || kind == "stop"
        let identity = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(preset: preset)
        let trace = try Trace(file: URL(fileURLWithPath: "host.jsonl"))
        let source = try SyntheticFrameSource(spec, trace: trace)
        let host = try Publisher(
            source: source, spec: spec, lan: lan, port: QUICLink.port, identity: identity,
            peer: viewer, trace: trace)
        let finished = DispatchSemaphore(value: 0)
        let ledger = Locked<InputAuthority?>(nil)
        let shutdown = Locked((held: 0, reason: Fault.closed))
        let samples = Locked([Snapshot]())
        let abrupt = Locked(false)
        host.onListening = { port in
            let pin = identity.pin.display.filter { !$0.isWhitespace }
            FileHandle.standardOutput.write(Data("\(port) \(pin)\n".utf8))
        }
        host.onViewing = { [weak host] session in
            guard let host, host.acceptsInput == interaction else {
                host?.stop(.unauthorized)
                return
            }
            if interaction {
                do {
                    let a = try InputAuthority(
                        session: session, geometry: host.geometry.generation,
                        injector: Sink(), trace: trace)
                    ledger.withLock { $0 = a }
                    let grant = try a.enableLocally(now: Mono.ns, permitted: true)
                    try host.send(.grant, id: grant.id, body: grant.body)
                } catch { host.stop(.unauthorized) }
            }
        }
        host.onControl = { [weak host] packet in
            guard let a = ledger.snapshot else { throw Fault.unauthorized }
            if a.receive(packet, now: Mono.ns, permitted: true), packet.kind == .input {
                source.input(eventID: packet.id)
                if kind == "stop" && a.held == 1 {
                    // No application close packet and no prior remote button-up.
                    abrupt.withLock { $0 = true }
                    host?.stop(.transport)
                }
            }
        }
        host.onTick = { [weak host] now in
            guard let host else { return }
            if let packet = ledger.snapshot?.tick(now: now, localConsent: true, permitted: true) {
                try? host.send(packet.kind, id: packet.id, body: packet.body)
            }
            let t = now - trace.origin
            if samples.withLock({ $0.isEmpty || t - ($0.last?.ns ?? t) >= 1_000_000_000 }) {
                guard SessionGuard.onConsole else {
                    host.stop(.closed)
                    return
                }
                let row = Snapshot(
                    ns: t, rss: Endurance.rss(), pending: host.pending,
                    thermal: ProcessInfo.processInfo.thermalState.rawValue,
                    rate: host.currentRate, transfer: host.measuredTransfer)
                samples.withLock { $0.append(row) }
            }
        }
        host.onStop = { reason in
            let a = ledger.snapshot
            shutdown.withLock { $0 = (a?.held ?? 0, reason) }
            a?.revoke(.disconnect, terminal: true)
            finished.signal()
        }
        host.start()
        defer { host.stop() }
        // If the attending driver disappears, immediately shut down.
        DispatchQueue.global().async {
            _ = readLine()
            host.stop(.closed)
        }
        guard finished.wait(timeout: .now() + 260) == .success else { throw Fault.timeout }
        let readback = try host.finalEncoderReadback()
        try trace.flush()
        let a = ledger.snapshot
        let summary = Summary(
            origin: trace.origin, readback: readback, samples: samples.snapshot,
            authenticated: host.session != 0, abrupt: abrupt.snapshot, heldBefore: shutdown.snapshot.held,
            heldAfter: a?.held ?? 0, failedReleases: a?.releaseFailures ?? 0, pending: host.pending,
            drops: host.dropped, transfer: host.measuredTransfer, stop: shutdown.snapshot.reason.rawValue)
        try JSONEncoder().encode(summary).write(to: URL(fileURLWithPath: "host.json"), options: .atomic)
        guard summary.authenticated, readback.hardwareProperty == true, summary.heldAfter == 0,
            summary.failedReleases == 0, summary.pending == 0, trace.total(.encoded) > 0,
            kind != "stop" || (summary.abrupt && summary.heldBefore == 1)
        else { throw Fault.validation }
    }
}
#endif
