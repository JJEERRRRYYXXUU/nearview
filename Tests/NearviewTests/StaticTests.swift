#if canImport(Testing)
import ClientCore
import Foundation
import TransportCore
@testable import HostCore
import MediaCore
import SharedProtocol
import Testing
import Verification

extension VerificationTests {
    @Test func companionLoopback() throws { try CompanionChecks.run() }

    @Test func quietStreamRecoversWithoutNewPixels() throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec()
        let tx = try Trace()
        let rx = try Trace()
        let video = try SyntheticFrameSource(spec, trace: tx)
        let tone = ToneSource(video: video)
        let host = try Publisher(
            source: tone, spec: spec, lan: .loopbackOnly, port: 0,
            identity: a, peer: b.pin, trace: tx, profile: .textPriority)
        let port = Locked<UInt16?>(nil)
        func waitFor(seconds: UInt64 = 4, line: UInt = #line, _ predicate: () -> Bool) throws {
            let deadline = Mono.ns + seconds * 1_000_000_000
            while !predicate() {
                guard Mono.ns < deadline else { throw CheckError("quiet stream timeout at line \(line)") }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        host.onListening = { number in port.withLock { $0 = number } }
        host.start()
        defer { host.stop() }
        try waitFor { port.snapshot != nil }
        let viewer = try Receiver(
            host: LAN.loopbackOnly.address, port: #require(port.snapshot),
            identity: b, peer: a.pin, trace: rx, deviceAudio: false)
        viewer.audio?.set(muted: true, volume: 1)
        viewer.start()
        defer { viewer.stop() }
        try waitFor { rx.total(.decoded) >= 10 && rx.total(.audioDecode) >= 10 }
        video.freeze(true)
        tone.pauseTone(true)
        try waitFor { tx.features.local().idle && host.pending == 0 }
        let captures = tx.total(.f2)
        let last = rx.total(.decoded)
        let blocks = rx.total(.audioDecode)
        try #require(viewer.send(.refresh, id: Mono.ns))
        try waitFor { rx.total(.decoded) > last && host.pending == 0 }
        // Beyond the six-second transport idle timeout. There are no screen
        // changes and no silent Opus packets to keep the child stream open.
        // Count source callbacks AND measure real elapsed silence. The number
        // of coalesced timer firings is not a clock on a virtualized runner.
        let start = Mono.ns
        let initial = tx.total(.idle)
        try waitFor(seconds: 12) { Mono.ns - start >= 7_000_000_000 && tx.total(.idle) >= initial + 160 }
        #expect(viewer.active && tx.features.local().idle)
        #expect(tx.total(.refined) == 1 && tx.total(.f2) == captures)
        #expect(rx.total(.decoded) == last + 1 && rx.total(.audioDecode) == blocks)
        #expect(rx.total(.audioUnavailable) == 0 && tx.total(.audioUnavailable) == 0)
        tone.pauseTone(false)
        try waitFor { rx.total(.audioDecode) >= blocks + 10 }
        #expect(rx.total(.decoded) == last + 1)
    }

    @Test func independentStationaryFeatures() throws {
        for feature in [Capabilities.staticTextRefineV1, .idlePowerSaveV1] {
            let a = try DeviceIdentity.ephemeral()
            let b = try DeviceIdentity.ephemeral()
            let spec = try VideoSpec()
            let tx = try Trace()
            let rx = try Trace()
            let source = try SyntheticFrameSource(spec, trace: tx)
            source.freeze(true)
            let host = try Publisher(
                source: source, spec: spec, lan: .loopbackOnly, port: 0, identity: a,
                peer: b.pin, trace: tx, profile: .textPriority)
            let port = Locked<UInt16?>(nil)
            let ready = DispatchSemaphore(value: 0)
            host.onListening = { value in
                port.withLock { $0 = value }
                ready.signal()
            }
            host.start()
            defer { host.stop() }
            try #require(ready.wait(timeout: .now() + 4) == .success)
            let viewer = try Receiver(
                host: LAN.loopbackOnly.address, port: #require(port.snapshot),
                identity: b, peer: a.pin, trace: rx, features: feature, deviceAudio: false)
            viewer.start()
            defer { viewer.stop() }
            let deadline = Mono.ns + 5_000_000_000
            while tx.total(.source) < 60 && Mono.ns < deadline { Thread.sleep(forTimeInterval: 0.01) }
            try #require(tx.total(.source) >= 60 && viewer.active)
            let refine = feature == .staticTextRefineV1
            #expect(viewer.negotiated == Capabilities.viewer.union(feature))
            #expect(tx.total(.captured) == 1)
            #expect(tx.total(.refined) == (refine ? 1 : 0))
            #expect(tx.features.local().idle == !refine)
            #expect(rx.total(.decoded) == (refine ? 2 : 1))
        }
    }

    @Test func settleThenImmediateWake() {
        var cadence = VideoCadence(profile: .textPriority, features: .extensionsV2)
        let start: UInt64 = 1_000_000_000
        #expect(cadence.due(at: start) == .wait)
        #expect(cadence.activity(dirty: true, at: start) == true)
        for i in UInt64(1)...120 {
            let now = start + i * 16_666_667
            #expect(cadence.activity(dirty: true, at: now) == false)
            #expect(cadence.due(at: now + 16_666_666) == .wait)
        }
        let settled = start + 120 * 16_666_667 + VideoCadence.dwellNS
        #expect(cadence.due(at: settled - 1) == .wait)
        #expect(cadence.due(at: settled) == .refine)
        cadence.refined()
        #expect(cadence.due(at: settled + 1) == .idle)
        cadence.enterIdle()
        #expect(cadence.due(at: settled + 600_000_000_000) == .wait)
        let wake = settled + 601_000_000_000
        #expect(cadence.activity(dirty: false, at: wake) == true)
        #expect(!cadence.idle)
        #expect(cadence.due(at: wake + VideoCadence.dwellNS) == .idle)
        cadence.enterIdle()
        #expect(cadence.activity(dirty: true, at: wake + VideoCadence.dwellNS + 1) == true)
        #expect(!cadence.idle)
        #expect(cadence.due(at: wake + VideoCadence.dwellNS * 2 + 1) == .refine)
    }

    @Test func profileAndVersionGates() {
        var balanced = VideoCadence(profile: .balanced, features: .extensionsV2)
        var one = VideoCadence(profile: .textPriority, features: .legacy)
        var qualityOnly = VideoCadence(profile: .textPriority, features: .staticTextRefineV1)
        _ = balanced.activity(dirty: true, at: 1)
        _ = one.activity(dirty: true, at: 1)
        _ = qualityOnly.activity(dirty: true, at: 1)
        #expect(balanced.due(at: 500_000_000) == .refine)
        #expect(!one.caches && one.due(at: 500_000_000) == .wait)
        #expect(qualityOnly.due(at: 500_000_000) == .refine)
        qualityOnly.refined()
        #expect(qualityOnly.due(at: 900_000_000) == .wait)
        let frames = FrameCursor()
        frames.suppressUnchanged(true)
        #expect(frames.next(changed: false) == 1)
        #expect(frames.next(changed: false) == nil)
        #expect(frames.next(changed: true) == 2)
        #expect(frames.repeatAfter(1) == nil)
        #expect(frames.repeatAfter(2) == 3)
        #expect(frames.next(changed: true) == 4)
        frames.suppressUnchanged(false)
        #expect(frames.next(changed: false) == 5)
    }

    @Test func statisticsWireAndRates() throws {
        let trace = try Trace()
        let origin = trace.origin
        trace.mark(.videoActive, at: origin)
        trace.mark(.videoBytes, count: 1_500_000, at: origin + 1)
        trace.mark(.refined, 2, at: origin + 2)
        trace.mark(.videoIdle, at: origin + 1_000_000_000)
        trace.mark(.audioCapture, 1)
        trace.mark(.audioEncode, 1)
        trace.mark(.audioDepth, count: 60)
        trace.mark(.textSent, count: 1)
        let a = trace.features.local(at: origin + 2_000_000_000)
        #expect(a.activeKbps == 12_000 && a.idleKbps == 0)
        #expect(a.refinements == 1 && a.idleEntries == 1 && a.idle)
        #expect(a.transfers == 1 && a.wire.count == 36)
        let packet = try Packet(.featureStats, session: 1, id: 2, body: a.wire)
        var framer = Framer()
        let message = try #require(framer.push(packet.encoded).first)
        let b = try FeatureStatistics(wire: message.body)
        #expect(b.transfers == 0 && b.wire == a.wire)
        #expect(b.encoded == 1 && b.captured == 1 && b.depthMS == 60)
        for i in [0, 17, 18, 19] {
            var bad = a.wire
            bad[i] = 255
            #expect(throws: Fault.self) { try FeatureStatistics(wire: bad) }
        }
        trace.mark(.videoEnd, at: origin + 3_000_000_000)
        #expect(trace.features.local(at: origin + 60_000_000_000).activeKbps == 12_000)
    }
}
#endif
