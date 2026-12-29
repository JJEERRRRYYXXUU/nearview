import ClientCore
import Foundation
import HostCore
import MediaCore
import SharedProtocol
import TransportCore
import Verification

/// Compile this same entry point against each version's unmodified libraries.
/// The driver cross-connects the pipes. No keychain, real desktop or input.
@main enum Peer {
    private static func reply(_ line: String) {
        FileHandle.standardOutput.write(Data((line + "\n").utf8))
    }
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 4, ["v1", "v2"].contains(args[3]), ["host", "viewer"].contains(args[1]),
            ["h264", "hevc"].contains(args[2]),
            isatty(STDIN_FILENO) == 0, isatty(STDOUT_FILENO) == 0
        else { throw Fault.validation }
        #if CURRENT_PEER
        var common = Capabilities.viewer.union(.metrics)
        if args[3] == "v2" {
            common.formUnion([.overlayDirectConnect, .clipboardTextV1, .staticTextRefineV1, .idlePowerSaveV1])
        }
        #endif
        let identity = try DeviceIdentity.ephemeral()
        reply(identity.pin.display)
        guard let pin = readLine() else { throw Fault.missing }
        let peer = try Fingerprint(pin)
        let trace = try Trace(metrics: SessionMetrics())
        if args[1] == "host" {
            let spec = try VideoSpec(preset: args[2] == "hevc" ? .hevcRealtime : .h264Realtime)
            let publisher = try Publisher(
                source: SyntheticFrameSource(spec, trace: trace), spec: spec,
                lan: .loopbackOnly, port: 0, identity: identity, peer: peer, trace: trace)
            publisher.onListening = { reply(String($0)) }
            publisher.start()
            defer { publisher.stop() }
            guard readLine() == "finish", publisher.hardware == true, trace.total(.f4) >= 60,
                !publisher.acceptsInput
            else { throw Fault.validation }
            #if CURRENT_PEER
            guard publisher.negotiated == common else { throw Fault.unsupported }
            #endif
            reply("confirmed")
        } else {
            guard let line = readLine(), let port = UInt16(line) else { throw Fault.missing }
            let ready = DispatchSemaphore(value: 0)
            #if CURRENT_PEER
            // Offer all path extensions to the original v2 parser as a viewer.
            let receiver = try Receiver(
                host: LAN.loopbackOnly.address, port: port, identity: identity, peer: peer, trace: trace,
                viaOverlay: true)
            #else
            let receiver = try Receiver(
                host: LAN.loopbackOnly.address, port: port, identity: identity, peer: peer, trace: trace)
            #endif
            receiver.onFrame = { _ in if trace.total(.decoded) == 60 { ready.signal() } }
            receiver.start()
            defer { receiver.stop() }
            guard ready.wait(timeout: .now() + 8) == .success, receiver.hardware == true, receiver.active
            else { throw Fault.validation }
            #if CURRENT_PEER
            guard receiver.negotiated == common else { throw Fault.unsupported }
            #endif
            reply("done")
            guard readLine() == "finish" else { throw Fault.closed }
        }
    }
}
