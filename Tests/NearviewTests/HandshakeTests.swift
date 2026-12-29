#if canImport(Testing)
import ClientCore
import Foundation
import HostCore
import SharedProtocol
import Testing
import TransportCore
import Verification

extension VerificationTests {
    @Test func negotiateFeatures() throws {
        let spec = try VideoSpec()
        let supported: Capabilities = [.viewer, .overlayDirectConnect, .idlePowerSaveV1]
        let chosen = try WireRevision.current.negotiate(.known, supported: supported, spec: spec)
        #expect(chosen == supported)
        #expect(!chosen.contains(.interaction))
        #expect(!chosen.contains(.audioOpusV1))
        #expect(try WireRevision.legacy.negotiate(.phone, supported: .known, spec: spec) == .phone)
        #expect(WireRevision.legacy.offer(.known) == .legacy)
        #expect(throws: Fault.unsupported) {
            try WireRevision.current.negotiate(
                [.h264, .bt709], supported: .known, spec: VideoSpec(preset: .hevcRealtime))
        }
    }

    @Test func multiDisplayIsOptional() throws {
        let future = Capabilities(rawValue: (1 << 15) | Capabilities.viewer.rawValue)
        #expect(try Capabilities(wire: future.wire) == [.multiDisplay, .viewer])
        #expect(try !Capabilities(wire: Data([63, 255])).contains(.sessionStateV1))
        #expect(throws: Fault.unsupported) { try Capabilities(wire: Data([0x80, 1])) }
        #expect(throws: Fault.malformed) { try Capabilities(wire: Data([0, 15, 0])) }
    }

    @Test func featureWireVectors() throws {
        #expect(Capabilities.known.wire == Data([255, 255]))
        #expect(
            try Capabilities(wire: Data([7, 255])).isDisjoint(with: [.pathStatsV1, .feedbackStreamV1, .viaOverlay]))
        let view = try Geometry(123, width: 1280, height: 720)
        for revision in WireRevision.allCases {
            let offered = revision.offer(.known)
            let reply = try revision.reply(session: 1, geometry: view, selected: offered)
            #expect(reply.body.count == (revision == .legacy ? 12 : 14))
            var parser = Framer()
            var received = [Packet]()
            for byte in reply.encoded { received += try parser.push(Data([byte])) }
            try parser.finish()
            #expect(received == [reply])
            let (result, flags) = try revision.parse(reply, offered: offered)
            #expect(result == view && flags == offered)
            let other: WireRevision = revision == .legacy ? .current : .legacy
            #expect(throws: Fault.malformed) { try other.parse(reply, offered: .known) }
            if revision == .current {
                #expect(throws: Fault.unsupported) { try revision.parse(reply, offered: .viewer) }
            }
        }
    }

    @Test func mixedVersionStreaming() throws {
        for legacySide in [SessionRole.host, .viewer] {
            let a = try DeviceIdentity.ephemeral()
            let b = try DeviceIdentity.ephemeral()
            let spec = try VideoSpec()
            let host = try Publisher(
                source: SyntheticFrameSource(spec), spec: spec, lan: .loopbackOnly, port: 0,
                identity: a, peer: b.pin, trace: Trace(),
                revisions: legacySide == .host ? [.legacy] : WireRevision.allCases)
            let port = Locked<UInt16?>(nil)
            let ready = DispatchSemaphore(value: 0)
            host.onListening = { number in
                port.withLock { $0 = number }
                ready.signal()
            }
            host.start()
            defer { host.stop() }
            try #require(ready.wait(timeout: .now() + 4) == .success)
            let receiver = try Receiver(
                host: LAN.loopbackOnly.address, port: #require(port.snapshot), identity: b, peer: a.pin,
                trace: Trace(), revisions: legacySide == .viewer ? [.legacy] : WireRevision.allCases)
            let frame = DispatchSemaphore(value: 0)
            receiver.onFrame = { _ in frame.signal() }
            receiver.start()
            defer { receiver.stop() }
            try #require(frame.wait(timeout: .now() + 5) == .success)
            #expect(receiver.negotiated == .viewer)
            #expect(host.negotiated == .viewer)
        }
    }
}
#endif
