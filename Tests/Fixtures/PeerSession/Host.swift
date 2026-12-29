import Foundation
import HostCore
import MediaCore
import NativePeer
import SharedProtocol
import TransportCore

/// Private pipes to the local test runner carry a synthetic offer and public
/// fingerprints. Never publish an ID, capture the desktop or accept input.
private func emit(_ value: String) {
    FileHandle.standardOutput.write(Data((value + "\n").utf8))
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
                pub.onStop = { _ in emit("END") }
                return pub
            }
            emit("ARMED")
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
