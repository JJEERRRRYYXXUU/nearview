#if canImport(Testing)
import ClientCore
import Foundation
import HostCore
import InputCore
import MediaCore
import SharedProtocol
import Testing
@testable import TransportCore
import Verification

private final class TrackedCapture: AudioFrameSource, @unchecked Sendable {
    struct Counts {
        var starts = 0, stops = 0, active = 0, peak = 0
    }
    let source: ToneSource, counts: Locked<Counts>
    let running = Locked(false)
    var cursor: FrameCursor { source.cursor }
    init(_ spec: VideoSpec, trace: Trace, counts: Locked<Counts>) throws {
        source = try ToneSource(video: SyntheticFrameSource(spec, trace: trace))
        self.counts = counts
    }
    func setAudioSink(_ sink: ((StereoBlock) -> Void)?) { source.setAudioSink(sink) }
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        counts.withLock {
            $0.starts += 1
            $0.active += 1
            $0.peak = max($0.active, $0.peak)
        }
        running.withLock { $0 = true }
        try await source.start(deliver: deliver, failure: failure)
    }
    func stop() async {
        await source.stop()
        guard running.snapshot else { return }
        // Deliberately delay release to expose overlapping capture lifetimes.
        try? await Task.sleep(for: .milliseconds(20))
        counts.withLock {
            $0.stops += 1
            $0.active -= 1
        }
        running.withLock { $0 = false }
    }
}

extension VerificationTests {
    @MainActor private func until(_ label: String, _ predicate: () -> Bool) async throws {
        let timeout = Mono.ns + 6_000_000_000
        while !predicate() {
            guard Mono.ns < timeout else { throw CheckError("Reconnect timeout: \(label)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func interruptedPacedStreamDoesNotFinishPartialPicture() throws {
        // Use the real QUIC link without a feedback companion, so the feedback
        // close cannot win the race and conceal a truncated primary stream.
        let a = try DeviceIdentity.ephemeral(), b = try DeviceIdentity.ephemeral()
        let host = try QUICHost(lan: .loopbackOnly, port: 0, identity: a, peer: b.pin)
        let port = Locked<UInt16?>(nil)
        let bound = DispatchSemaphore(value: 0), ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let server = Locked<QUICLink?>(nil)
        let reason = Locked<Fault?>(nil), partialDelivered = Locked(false)
        let hello = try Packet(.hello, session: 1, id: 1, body: Capabilities.viewer.wire)
        let prefix = try Packet(
            .accepted, session: 1, id: 1, body: Geometry(1, width: 960, height: 540).wire + Capabilities.viewer.wire)
        // Even at full speed the paced body needs over six seconds.
        let picture = try Packet(.picture, session: 1, id: 1, body: Data(repeating: 1, count: 1_000_000))
        host.onReady = { number in port.withLock { $0 = number }; bound.signal() }
        host.onAccept = { link in
            server.withLock { $0 = link }
            link.onPacket = { [weak link] packet in
                guard packet == hello, link?.send(prefix) == true,
                    link?.send(picture, budget: WANBudget(kbps: 1200)) == true
                else { throw Fault.state }
            }
            link.start()
        }
        host.start()
        defer { host.stop() }
        try #require(bound.wait(timeout: .now() + 4) == .success)
        let client = try QUICLink.client(
            host: LAN.loopbackOnly.address, port: #require(port.snapshot), identity: b, peer: a.pin)
        client.onReady = { [weak client] in _ = client?.send(hello) }
        client.onPacket = { packet in
            if packet == prefix { ready.signal() } else { partialDelivered.withLock { $0 = true } }
        }
        client.onClose = { fault in reason.withLock { $0 = fault }; stopped.signal() }
        client.start()
        defer { client.close() }
        try #require(ready.wait(timeout: .now() + 5) == .success)
        Thread.sleep(forTimeInterval: 0.08)
        let sending = try #require(server.snapshot)
        try #require(sending.pendingBytes > 0)
        sending.close(.timeout)
        try #require(stopped.wait(timeout: .now() + 5) == .success)
        #expect(
            reason.snapshot == .transport || reason.snapshot == .closed,
            "Truncated stream ended with \(String(describing: reason.snapshot))")
        #expect(!partialDelivered.snapshot)
    }

    @Test func interruptedPictureRequiresFreshConnection() throws {
        let image = try Packet(.picture, session: 7, id: 11, body: Data(repeating: 0, count: 512))
        let complete = image.encoded
        for split in [1, Packet.header - 1, Packet.header, complete.count - 1] {
            var framer = Framer(audioOnly: false)
            #expect(try framer.push(complete.prefix(split)).isEmpty)
            #expect(try QUICLink.receiveEnd(framer, final: false, failed: false) == nil)
            for final in [false, true] {
                #expect(try QUICLink.receiveEnd(framer, final: final, failed: true) == .transport)
            }
            #expect(throws: Fault.malformed) { try QUICLink.receiveEnd(framer, final: true, failed: false) }
        }
        var fresh = Framer(audioOnly: false)
        #expect(try fresh.push(complete) == [image])
        #expect(try QUICLink.receiveEnd(fresh, final: true, failed: false) == .closed)
        var invalid = complete
        invalid[6] = 1
        #expect(throws: Fault.malformed) { try fresh.push(invalid) }
    }

    @Test func viewerIntentCutoffs() throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let endpoint = ViewerReturn.Endpoint(address: "host.lan", port: 3210, viewer: b.pin, host: a.pin)
        var intent = ViewerReturn()
        intent.connected(endpoint, generation: nil)
        intent.suspend()
        #expect(intent.resume() == nil)
        for fault in [Fault.hostStopped, .unauthorized, .localNetworkDenied, .hardware, .malformed] {
            intent.connected(endpoint, generation: 41)
            #expect(intent.retryDelayMS(for: fault) == nil)
            intent.suspend()
            #expect(intent.resume() == nil)
        }
        intent.connected(endpoint, generation: 35)
        #expect(intent.retryDelayMS(for: .transport) == 0)
        #expect(intent.retryDelayMS(for: .timeout) == 250)
        intent.suspend()
        intent.suspend()
        #expect(intent.retryDelayMS(for: .closed) == nil)
        #expect(intent.resume() == endpoint)
        #expect(intent.resume() == nil)
        for _ in 0..<12 { _ = intent.retryDelayMS(for: .transport) }
        #expect(intent.endpoint == nil && intent.generation == nil)
    }

    @Test @MainActor func armedViewerCycles() async throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(width: 960, height: 540)
        let counts = Locked(TrackedCapture.Counts())
        let host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: a, peer: b.pin)
        defer { host.stop() }
        let authority = Locked<InputAuthority?>(nil)
        let reports = Locked<Trace?>(nil)
        let sessions = Locked(Set<UInt64>())
        var waits = 0
        host.onWaiting = { waits += 1 }
        host.start { arm in
            let tx = try Trace()
            let pub = try Publisher(
                source: TrackedCapture(spec, trace: tx, counts: counts),
                spec: spec, lan: .loopbackOnly, identity: a, peer: b.pin, trace: tx, sharing: arm)
            reports.withLock { $0 = tx }
            pub.onViewing = { [weak pub] session in
                guard let pub else { return }
                sessions.withLock { $0.insert(session) }
                let ledger = try? InputAuthority(
                    session: session, geometry: pub.geometry.generation, injector: MockInputInjector(), trace: tx)
                authority.withLock { $0 = ledger }
            }
            pub.onControl = { packet in
                _ = authority.snapshot?.receive(packet, now: Mono.ns, permitted: true)
            }
            pub.onStop = { _ in authority.snapshot?.revoke(.disconnect, terminal: true) }
            return pub
        }
        try await until("bind") { host.port != nil }
        let port = try #require(host.port)
        let endpoint = ViewerReturn.Endpoint(address: LAN.loopbackOnly.address, port: port, viewer: b.pin, host: a.pin)
        var intent = ViewerReturn()
        #expect(counts.snapshot.starts == 0)
        // Initial connection, five automatic returns, one timeout retry, then a manual connection.
        for cycle in 0...7 {
            let rx = try Trace()
            let viewer = try Receiver(
                host: endpoint.address, port: port, identity: b, peer: a.pin,
                trace: rx, offersInput: true, viaOverlay: true, deviceAudio: false, resuming: intent.generation)
            defer { viewer.stop() }
            let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] p in
                viewer?.send(p.kind, id: p.id, body: p.body) ?? false
            }
            let cutoff = Locked<Fault?>(nil)
            viewer.onStop = { fault in
                remote.invalidate()
                cutoff.withLock { $0 = fault }
            }
            viewer.onView = { remote.setGeometry($0.generation) }
            viewer.onControl = { try remote.receive($0) }
            viewer.start()
            try await until("video and Opus \(cycle)") {
                rx.total(.decoded) >= 4 && rx.total(.audioDecode) >= 8 && authority.snapshot?.session == viewer.session
            }
            let pub = try #require(host.viewer)
            let tx = try #require(reports.snapshot)
            let ledger = try #require(authority.snapshot)
            #expect(viewer.sharingGeneration == host.generation)
            #expect(viewer.negotiated.contains([.audioOpusV1, .sessionStateV1, .feedbackStreamV1]))
            #expect(!remote.interactive && ledger.held == 0 && ledger.permission == .viewOnly)
            #expect(!viewer.clipboard.consent.enabled && !pub.clipboard.consent.active)
            intent.connected(endpoint, generation: viewer.sharingGeneration)
            let text = Locked(false)
            viewer.clipboard.observe(
                change: { _ in }, delivery: { value, _ in text.withLock { $0 = value == "sample" } })
            viewer.clipboard.setEnabled(true)
            pub.clipboard.setEnabled(true)
            try await until("fresh consent") { pub.clipboard.consent.active && viewer.clipboard.consent.active }
            try #require(pub.clipboard.send("sample", types: []))
            try await until("clipboard") { text.snapshot }
            let grant = try ledger.enableLocally(now: Mono.ns, permitted: true)
            try pub.send(grant.kind, id: grant.id, body: grant.body)
            try await until("mock grant") { remote.interactive }
            try #require(remote.submit(.key(227, true)) && remote.submit(.key(4, true)))
            try await until("held keys") { ledger.held == 2 }
            if cycle == 7 {
                host.stop()
                #expect(ledger.held == 0 && host.phase == .stopped)
                try await until("explicit Stop") { cutoff.snapshot != nil }
                #expect(cutoff.snapshot == .hostStopped)
                #expect(intent.retryDelayMS(for: try #require(cutoff.snapshot)) == nil)
                intent.suspend()
                #expect(intent.resume() == nil)
                break
            }
            if cycle == 5 {
                // No release packet from the viewer. The host must clear the
                // ledger as soon as its watchdog declares a transport timeout.
                pub.stop(.timeout)
                #expect(ledger.held == 0)
                try await until("timeout propagated") { cutoff.snapshot != nil }
                let failure = try #require(cutoff.snapshot)
                let delay = intent.retryDelayMS(for: failure)
                #expect(delay == 0 && intent.endpoint == endpoint, "Host timeout surfaced as \(failure)")
                #expect(!remote.interactive)
            } else {
                remote.invalidate()
                if cycle == 6 { intent.cancel() }
                intent.suspend()
                viewer.stop()
            }
            try await until("drain \(cycle)") { host.phase == .waiting && counts.snapshot.active == 0 }
            #expect(host.port == port && ledger.held == 0 && ledger.releaseFailures == 0)
            #expect(pub.pending == 0 && !pub.clipboard.supported && !viewer.clipboard.supported)
            #expect(viewer.audio?.available == false && viewer.audio?.buffer.depthMS == 0)
            let delivered = (tx.total(.captured), tx.total(.audioCapture))
            try await Task.sleep(for: .milliseconds(40))
            #expect(tx.total(.captured) == delivered.0 && tx.total(.audioCapture) == delivered.1)
            let destination = intent.resume()
            #expect(destination == (cycle < 5 ? endpoint : nil))
            #expect(intent.resume() == nil)
        }
        try await until("end capture") { counts.snapshot.active == 0 }
        #expect(sessions.snapshot.count == 8 && waits == 8)
        #expect(counts.snapshot.starts == 8 && counts.snapshot.stops == 8 && counts.snapshot.peak == 1)
        // The same port is reusable, but an old background intent cannot enter the new share.
        let next = try ArmedHost(lan: .loopbackOnly, port: port, identity: a, peer: b.pin)
        defer { next.stop() }
        next.start { arm in
            let trace = try Trace()
            return try Publisher(
                source: TrackedCapture(spec, trace: trace, counts: counts), spec: spec, lan: .loopbackOnly,
                identity: a, peer: b.pin, trace: trace, sharing: arm)
        }
        try await until("port reuse") { next.port == port }
        let stale = try Receiver(
            host: endpoint.address, port: port, identity: b, peer: a.pin, trace: Trace(), deviceAudio: false,
            resuming: host.generation)
        let stopped = Locked<Fault?>(nil)
        stale.onStop = { reason in stopped.withLock { $0 = reason } }
        stale.start()
        defer { stale.stop() }
        try await until("reject old share") { stopped.snapshot != nil && next.phase == .waiting }
        #expect(stopped.snapshot == .hostStopped && !stale.active && counts.snapshot.starts == 8)
    }
}
#endif
