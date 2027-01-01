import Foundation
@testable import HostCore
import InputCore
import MediaCore
import NativePeer
import SharedProtocol
import TransportCore

/// Private pipes to the local test runner carry a synthetic offer and public
/// fingerprints. Never publish an ID, read a screen or inject a system event.
private func emit(_ value: String) {
    FileHandle.standardOutput.write(Data((value + "\n").utf8))
}
private final class RecordedInput: InputInjector {
    private let log = Locked([Injection]())
    func apply(_ action: Injection) -> Bool {
        log.withLock { $0.append(action) }
        if action == .button(.primary, true) { emit("HELD") }
        return true
    }
    var clean: Bool {
        let events = log.snapshot
        // Secondary click, two-axis scroll, cancelled switcher and Space.
        // Keyboard input immediately afterwards must own a fresh Command
        // down. Check the legacy drag + sticky teardown on every return.
        let sent: [Injection] = [
            .button(.secondary, true), .button(.secondary, false), .scroll(12, -8),
            .key(227, true), .key(43, true), .key(43, false), .key(41, true), .key(41, false), .key(227, false),
            .key(224, true), .key(80, true), .key(80, false), .key(224, false),
            .key(227, true), .key(6, true), .key(6, false), .key(227, false),
            .text("é漢🎹"), .key(40, true), .key(40, false), .key(224, true), .key(224, false),
            .key(227, true), .button(.primary, true),
        ]
        return events.count == sent.count + 2 && events.starts(with: sent)
            && Set(events.suffix(2).map { $0 == .key(227, false) ? 1 : $0 == .button(.primary, false) ? 2 : 0 }) == [1, 2]
    }
}
@main
struct SyntheticHost {
    nonisolated static func connect() throws -> any DirectListener {
        guard let engine = NativePeers.engine else { throw Fault.missing }
        let mac = try engine.restore(engine.generate())
        let offer = try mac.pairing(host: true, policy: "direct_only")
        var approved: PeerTarget
        do {
            defer { offer.shutdown() }
            let code = try offer.issue()
            guard code.hasLAN && code.valid else { throw Fault.missing }
            emit("CODE " + code.code)
            emit("HOST " + mac.pin.display)
            let request = try offer.request()
            approved = request.candidate
            emit("DEVICE " + approved.pin.display)
            guard let line = readLine(), line == "MATCH", request.current else {
                request.deny()
                throw Fault.unauthorized
            }
            try request.approve()
        }
        return try mac.listen(for: approved, policy: "direct_only")
    }
    @MainActor static func main() async {
        guard isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0 else { exit(2) }
        do {
            let listener = try await Task.detached { try connect() }.value
            let host = ArmedHost(direct: listener)
            defer { host.stop() }
            let spec = try VideoSpec(width: 960, height: 540)
            let interactive = CommandLine.arguments.contains("--test-grant")
            let active = Locked<HostControl?>(nil)
            host.onWaiting = { emit("WAIT") }
            host.onFailure = { _ in emit("STOPPED") }
            host.start { arm in
                let trace = try Trace()
                let source = try GeneratedDisplays(
                    source: ToneSource(video: SyntheticFrameSource(spec, trace: trace)),
                    alternate: SyntheticFrameSource(VideoSpec(width: 1024, height: 768)).frame(id: 1))
                let pub = try Publisher(
                    source: source, spec: spec, lan: nil, identity: nil, peer: listener.peer, trace: trace, sharing: arm
                )
                pub.onViewing = { _ in emit("VIEW") }
                if interactive {
                    let sink = RecordedInput()
                    let bridge = HostControl(
                        publisher: pub, display: 1, trace: trace,
                        environment: .init(local: { true }, console: { true }, capture: { true },
                                           permitted: { true }, make: { _, _ in sink }))
                    active.withLock { $0 = bridge }
                    pub.onStop = { _ in
                        bridge.shutdown(.disconnect)
                        emit(sink.clean ? "END" : "FAILED-LEDGER")
                    }
                } else {
                    pub.onStop = { _ in emit("END") }
                }
                return pub
            }
            emit("ARMED")
            if interactive {
                let line = await Task.detached { readLine() }.value
                guard line == "APPROVE", let bridge = active.snapshot, !bridge.interactive,
                    !host.keepsInteractive else { throw Fault.unauthorized }
                try bridge.enableFromLocalAction()
            }
            let command = await Task.detached { readLine() }.value
            guard command == "STOP" else { throw Fault.state }
            host.stop()
            emit("OFF")
            // Keep the host alive until the viewer observes the terminal frame.
            _ = await Task.detached { readLine() }.value
        } catch {
            emit("FAIL")
            exit(1)
        }
    }
}
