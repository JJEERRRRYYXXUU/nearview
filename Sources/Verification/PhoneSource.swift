#if os(macOS)
import Foundation
import HostCore
import SharedProtocol
import TransportCore

/// One disposable, view-only source for the phone verification runner. Only
/// public, per-run certificate pins and the ephemeral port cross the pipes.
public enum PhoneSource {
    public static func run(hevc: Bool) throws {
        guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0,
            let line = readLine(), line.utf8.count == 32
        else { throw Fault.missing }
        let viewer = try Fingerprint(line)
        let identity = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(preset: hevc ? .hevcRealtime : .h264Realtime)
        let tx = try Trace()
        let publisher = try Publisher(
            source: SyntheticFrameSource(spec, trace: tx), spec: spec, lan: .loopbackOnly, port: 0,
            identity: identity, peer: viewer, trace: tx)
        let stopped = DispatchSemaphore(value: 0)
        let seen = Locked(false)
        publisher.onListening = { port in
            let pin = identity.pin.display.replacingOccurrences(of: " ", with: "")
            FileHandle.standardOutput.write(Data("\(port) \(pin)\n".utf8))
        }
        publisher.onViewing = { _ in seen.withLock { $0 = true } }
        let reason = Locked<Fault?>(nil)
        publisher.onStop = { value in
            reason.withLock { $0 = value }
            stopped.signal()
        }
        publisher.start()
        defer { publisher.stop() }
        guard stopped.wait(timeout: .now() + 120) == .success else { throw Fault.timeout }
        publisher.waitForEncoder()
        let encoded = tx.total(.encoded)
        try require(
            seen.snapshot && !publisher.acceptsInput && publisher.pending == 0 && publisher.hardware == true
                && encoded >= 120 && encoded <= tx.total(.captured),
            "incomplete phone source (encoded \(encoded), viewing \(seen.snapshot), cutoff \(reason.snapshot?.rawValue ?? "none"))"
        )
        print("Encoded \(encoded) frames without granting input")
    }
}
#endif
