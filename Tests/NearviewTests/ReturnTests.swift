#if canImport(Testing)
import ClientCore
import Foundation
@testable import HostCore
import InputCore
import MediaCore
import NativePeer
import SharedProtocol
import Testing
@testable import TransportCore
@testable import Verification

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

/// Real iroh QUIC, ephemeral credentials and private-interface hints only.
/// No directory, system capture, pasteboard, audio output or OS injection.
struct PairedSockets: Sendable {
    let host, viewer: any PeerSecret
    let allowed, destination: PeerTarget

    static func make(mac: Enrollment = .inMemory()) async throws -> Self {
        guard let engine = NativePeers.engine else { throw Fault.missing }
        let phone = Enrollment.inMemory()
        let a = try mac.peerKey(using: engine)
        let b = try phone.peerKey(using: engine)
        let server = try a.pairing(host: true, policy: "direct_only")
        let client = try b.pairing(host: false, policy: "direct_only")
        defer {
            server.shutdown()
            client.shutdown()
        }
        let offer = try engine.preview(server.issue().code)
        guard offer.pin == a.pin, a.pin != b.pin else { throw Fault.validation }
        let receiving = Task.detached { try client.enroll(offer) }
        let request = try server.request()
        guard request.current, request.candidate.pin == b.pin else {
            request.deny()
            throw Fault.unauthorized
        }
        try mac.pair(request.candidate, using: engine)
        try request.approve()
        try await phone.pair(receiving.value, using: engine)
        guard let target = try phone.savedTarget(using: engine),
            let allowed = try mac.savedTarget(using: engine), target.pin == a.pin,
            try phone.peerKey(using: engine).pin == b.pin, try mac.peerKey(using: engine).pin == a.pin
        else { throw Fault.validation }
        return Self(host: a, viewer: b, allowed: allowed, destination: target)
    }

    func listen() async throws -> any DirectListener {
        try await Task.detached { try host.listen(for: allowed, policy: "direct_only") }.value
    }
    func connect() async throws -> any DirectTransport {
        try await Task.detached { try viewer.connect(to: destination, policy: "direct_only") }.value
    }
}

extension VerificationTests {
    @MainActor func until(_ label: String, _ predicate: () -> Bool) async throws {
        let timeout = Mono.ns + 6_000_000_000
        while !predicate() {
            guard Mono.ns < timeout else { throw CheckError("Reconnect timeout: \(label)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func interruptedPacedStreamDoesNotFinishPartialPicture() throws {
        // Use the real QUIC link without a feedback companion, so the feedback
        // close cannot win the race and conceal a truncated primary stream.
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let host = try QUICHost(lan: .loopbackOnly, port: 0, identity: a, peer: b.pin)
        let port = Locked<UInt16?>(nil)
        let bound = DispatchSemaphore(value: 0)
        let ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        let server = Locked<QUICLink?>(nil)
        let reason = Locked<Fault?>(nil)
        let partialDelivered = Locked(false)
        let hello = try Packet(.hello, session: 1, id: 1, body: Capabilities.viewer.wire)
        let prefix = try Packet(
            .accepted, session: 1, id: 1, body: Geometry(1, width: 960, height: 540).wire + Capabilities.viewer.wire)
        // Even at full speed the paced body needs over six seconds.
        let picture = try Packet(.picture, session: 1, id: 1, body: Data(repeating: 1, count: 1_000_000))
        host.onReady = { number in
            port.withLock { $0 = number }
            bound.signal()
        }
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
        client.onClose = { fault in
            reason.withLock { $0 = fault }
            stopped.signal()
        }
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

    #if os(macOS)
    @Test func anotherIdentityOrAnotherStartCannotInherit() throws {
        let approval = InteractiveApproval()
        let a = try DeviceIdentity.ephemeral().pin.display
        let b = try DeviceIdentity.ephemeral().pin.display
        #expect(approval.remember(12, peer: a))
        #expect(approval.permits(12, peer: a.lowercased().replacingOccurrences(of: " ", with: "-")))
        #expect(!approval.permits(12, peer: b))
        #expect(!approval.permits(12, peer: a))
        #expect(approval.remember(12, peer: a))
        #expect(!approval.permits(13, peer: a))
        #expect(!approval.remember(13, peer: a + "!"))
        #expect(approval.remember(13, peer: a))
        approval.finish()
        #expect(!approval.permits(13, peer: a))
        #expect(!approval.remember(13, peer: a))
    }

    /// Real authenticated LAN streams, in-memory trust and a synthetic display.
    /// Pair a second device *during* the first viewer's approved session. Neither
    /// the enrollment stream nor an early media attempt may displace that viewer.
    @Test @MainActor func livePairingAndViewerIsolation() async throws {
        let store = Enrollment.inMemory()
        let identity = try store.identity()
        let phone = try DeviceIdentity.ephemeral(), android = try DeviceIdentity.ephemeral()
        let laptop = try DeviceIdentity.ephemeral()
        try store.pair(phone.pin)
        let pairing = Pairing(.host, vault: store)
        pairing.load()
        let first = try #require(pairing.viewers.first)
        let host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: identity, peer: phone.pin)
        defer { host.stop() }
        let control = Locked<HostControl?>(nil), sink = PanelSink()
        let spec = try VideoSpec(width: 960, height: 540)
        host.start { arm in
            let trace = try Trace()
            let pub = try Publisher(source: TestPanels(), spec: spec, lan: .loopbackOnly, identity: identity,
                                    peer: arm.peer, trace: trace, sharing: arm)
            let bridge = HostControl(publisher: pub, display: 1, trace: trace,
                environment: .init(local: { true }, console: { true }, capture: { true }, permitted: { true },
                                   make: { _, _ in sink }))
            control.withLock { $0 = bridge }
            pub.onStop = { _ in bridge.shutdown(.disconnect) }
            return pub
        }
        try await until("live listener") { host.port != nil }
        let port = try #require(host.port)
        let listener = try #require(host.endpoint(direct: false))
        func join(_ device: DeviceIdentity) async throws -> (Receiver, RemoteController, HostControl, Trace) {
            let rx = try Trace()
            let viewer = try Receiver(host: LAN.loopbackOnly.address, port: port, identity: device, peer: identity.pin,
                                      trace: rx, offersInput: true, viaOverlay: true, deviceAudio: false)
            let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] packet in
                viewer?.send(packet.kind, id: packet.id, body: packet.body) ?? false
            }
            viewer.onStop = { _ in remote.invalidate() }
            viewer.onView = { remote.setGeometry($0.generation) }
            viewer.onControl = { try remote.receive($0) }
            viewer.start()
            try await until("admitted viewer") { host.viewer?.controlDisplay == 1 && rx.total(.decoded) > 0 }
            let bridge = try #require(control.snapshot)
            #expect(host.peer == device.pin && !host.keepsInteractive && !bridge.hostInteractiveAuthorized)
            #expect(!remote.interactive && !remote.hostInteractiveAuthorized && !remote.setInputEnabled(true))
            return (viewer, remote, bridge, rx)
        }
        let (a, remote, bridge, rx) = try await join(phone)
        defer { a.stop() }
        try bridge.enableFromLocalAction()
        try await until("phone approved") { host.keepsInteractive && remote.interactive }
        let frames = rx.total(.decoded)
        let offer = try Invitation.issue(addresses: ["10.0.0.2"], port: port, host: identity.pin)
        let server = try InvitationExchange.listening(offer, route: .loopbackOnly, identity: identity,
                                                       port: port, live: listener)
        let client = try InvitationExchange.connecting(offer, identity: android, address: LAN.loopbackOnly.address,
                                                       port: port, kind: .androidTablet)
        defer { client.cancel(); server.cancel() }
        var pending: Fingerprint?, hostResult: Fingerprint?, clientResult: Fingerprint?
        server.onCandidate = { pending = $0 }
        server.onFinish = { hostResult = try? $0.get() }
        client.onFinish = { clientResult = try? $0.get() }
        server.start()
        client.start()
        try await until("distinct enrollment ALPN") { pending == android.pin }
        #expect(server.viewerKind == .androidTablet)
        #expect(!listener.permits(android.pin) && host.peer == phone.pin)
        // A person comparing the two fingerprints can exceed the ordinary
        // media socket's six-second quiet period without exceeding the QR TTL.
        try await Task.sleep(for: .seconds(7))
        server.approve(android.pin)
        try await until("mutual confirmation") { hostResult == android.pin && clientResult == identity.pin }
        _ = try store.addViewer(android.pin, target: nil, kind: server.viewerKind, using: nil)
        _ = try store.addViewer(laptop.pin, target: nil, kind: .computer, using: nil)
        pairing.refreshViewers()
        try host.setViewers(pairing.confirmedViewers())
        #expect(pairing.viewers.count == 3 && listener.permits(laptop.pin))
        let challenger = try Receiver(host: LAN.loopbackOnly.address, port: port, identity: android, peer: identity.pin,
                                      trace: Trace(), offersInput: true, viaOverlay: true, deviceAudio: false)
        let denied = Locked(false)
        challenger.onStop = { _ in denied.withLock { $0 = true } }
        challenger.start()
        defer { challenger.stop() }
        try await until("second viewer rejected") { denied.snapshot && rx.total(.decoded) > frames }
        #expect(host.peer == phone.pin && host.keepsInteractive && remote.interactive)
        a.stop()
        try await until("phone drained") { host.phase == .waiting }
        #expect(host.keepsInteractive)
        let (b, next, _, _) = try await join(android)
        defer { b.stop() }
        #expect(!next.submit(.key(4, true)))
        b.stop()
        try await until("android drained") { host.phase == .waiting }
        let (again, fresh, approved, _) = try await join(phone)
        defer { again.stop() }
        try approved.enableFromLocalAction()
        try await until("new local approval") { fresh.interactive }
        sink.events.withLock { $0 = [] }
        try #require(fresh.submit(.key(4, true)))
        try await until("held key") { sink.events.snapshot == [.key(4, true)] }
        try #require(pairing.removeViewer(first))
        try host.setViewers(pairing.confirmedViewers())
        #expect(host.phase == .stopped && !host.keepsInteractive && !approved.interactive)
        #expect(sink.events.snapshot == [.key(4, true), .key(4, false)])
        #expect(!listener.permits(phone.pin) && host.viewer == nil)
        let restored = Pairing(.host, vault: store)
        restored.load()
        #expect(restored.viewers.map(\.pin) == [android.pin, laptop.pin])
        #expect(restored.viewers.first?.kind == .androidTablet)
        #expect(restored.viewers.first?.kind.tag == "android_tablet")
        #expect(try store.savedPeer() == nil)
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor
    func directAndCertificateViewersShareOneGate() async throws {
        let engine = try #require(NativePeers.engine)
        let credentials = Enrollment.inMemory()
        let local = try credentials.identity()
        let phone = try DeviceIdentity.ephemeral(), laptop = try DeviceIdentity.ephemeral()
        let peer = try await PairedSockets.make(mac: credentials)
        try credentials.rememberPolicy("direct_only")
        try credentials.pair(phone.pin)
        let records = try credentials.addViewer(laptop.pin, target: nil, kind: .computer, using: engine)
        try #require(records.count == 3)
        let host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: local, peer: phone.pin)
        defer { host.stop() }
        let source = Pairing(.host, vault: credentials, engine: engine)
        source.selectDirect(false)
        source.load()
        #expect(throws: Fault.self) { try source.prepareHostPeer() }
        #expect(throws: Fault.self) { try source.prepareHostPeer(on: .loopbackOnly) }
        let route = try #require(LAN.pairingRoute(in: LAN.interfaces()))
        let endpoint = try await QUICHost(direct: source.prepareHostPeer(on: route).listen())
        try host.include(endpoint)
        try host.setViewers(records)
        let control = Locked<HostControl?>(nil), sink = PanelSink()
        let spec = try VideoSpec(width: 960, height: 540)
        var publications = 0
        host.start { arm in
            publications += 1
            let trace = try Trace()
            let pub = try Publisher(source: TestPanels(), spec: spec, lan: arm.lan,
                                    identity: arm.lan == nil ? nil : local, peer: arm.peer,
                                    trace: trace, sharing: arm)
            let bridge = HostControl(publisher: pub, display: 1, trace: trace,
                environment: .init(local: { true }, console: { true }, capture: { true }, permitted: { true },
                                   make: { _, _ in sink }))
            control.withLock { $0 = bridge }
            pub.onStop = { _ in bridge.shutdown(.disconnect) }
            return pub
        }
        try await until("primary LAN port") { host.port != nil }
        let port = try #require(host.port)
        func open(direct: Bool) async throws -> (Receiver, RemoteController, Trace) {
            let rx = try Trace()
            let channel = direct ? try await peer.connect() : nil
            let viewer = try Receiver(host: direct ? "p2p" : LAN.loopbackOnly.address,
                                      port: direct ? 49515 : port, identity: direct ? nil : phone,
                                      peer: direct ? peer.host.pin : local.pin, trace: rx, direct: channel,
                                      offersInput: true, viaOverlay: !direct, deviceAudio: false)
            let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] packet in
                viewer?.send(packet.kind, id: packet.id, body: packet.body) ?? false
            }
            viewer.onStop = { _ in remote.invalidate() }
            viewer.onView = { remote.setGeometry($0.generation) }
            viewer.onControl = { try remote.receive($0) }
            viewer.start()
            return (viewer, remote, rx)
        }
        let (a, remote, rx) = try await open(direct: true)
        defer { a.stop() }
        try await until("direct display") { rx.total(.decoded) > 0 && host.viewer?.controlDisplay == 1 }
        #expect(host.peer == peer.viewer.pin && host.lan == nil && !remote.interactive)
        try #require(control.snapshot).enableFromLocalAction()
        try await until("direct approval") { remote.interactive && host.keepsInteractive }
        let inactive = try #require(records.first { $0.pin == laptop.pin })
        let remaining = try credentials.removeViewer(inactive, using: engine)
        try host.setViewers(remaining)
        let baseline = rx.total(.decoded)
        let other = try Receiver(host: LAN.loopbackOnly.address, port: port, identity: phone, peer: local.pin,
                                 trace: Trace(), offersInput: true, viaOverlay: true, deviceAudio: false)
        let rejected = Locked(false)
        other.onStop = { _ in rejected.withLock { $0 = true } }
        other.start()
        defer { other.stop() }
        try await until("busy across families") { rejected.snapshot && rx.total(.decoded) > baseline }
        #expect(remote.interactive && host.keepsInteractive && publications == 1)
        a.stop()
        try await until("direct drain") { host.phase == .waiting }
        try #require(host.keepsInteractive)
        let (b, next, output) = try await open(direct: false)
        defer { b.stop() }
        try await until("LAN display") { output.total(.decoded) > 0 && host.viewer?.controlDisplay == 1 }
        #expect(host.peer == phone.pin && host.lan == .loopbackOnly && publications == 2)
        #expect(!host.keepsInteractive && !next.hostInteractiveAuthorized && !next.setInputEnabled(true))
        #expect(!next.submit(.key(4, true)) && sink.events.snapshot.isEmpty)
        #expect(try credentials.hostViewers(using: engine) == remaining)
    }

    @Test @MainActor func fiveApprovedLANReturns() async throws {
        try await approvedReturns(nil)
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func fiveApprovedDirectReturns() async throws {
        try await approvedReturns(PairedSockets.make())
    }

    // Use the production authenticated transports, watchdog, grants, media and
    // release path. Only the screen, local click and OS injection are synthetic.
    @MainActor private func approvedReturns(_ direct: PairedSockets?) async throws {
        let a = try DeviceIdentity.ephemeral(), b = try DeviceIdentity.ephemeral()
        let mac = direct?.host.pin ?? a.pin, phone = direct?.viewer.pin ?? b.pin
        let host: ArmedHost
        if let direct { host = try await ArmedHost(direct: direct.listen()) }
        else { host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: a, peer: phone) }
        defer { host.stop() }
        let control = Locked<HostControl?>(nil), sink = PanelSink()
        let targets = Locked([UInt32]()), permitted = Locked(true)
        let grants = Locked(Set<UInt64>())
        let spec = try VideoSpec(width: 960, height: 540)
        host.start { arm in
            let tx = try Trace()
            let pub = try Publisher(
                source: TestPanels(), spec: spec, lan: direct == nil ? .loopbackOnly : nil,
                identity: direct == nil ? a : nil, peer: phone, trace: tx, sharing: arm)
            let bridge = HostControl(
                publisher: pub, display: 1, trace: tx,
                environment: .init(
                    local: { true }, console: { true }, capture: { true }, permitted: { permitted.snapshot },
                    make: { screen, _ in
                        targets.withLock { $0.append(screen) }
                        return sink
                    }))
            control.withLock { $0 = bridge }
            pub.onStop = { _ in bridge.shutdown(.disconnect) }
            return pub
        }
        try await until("listen") { host.port != nil }
        let port = try #require(host.port)
        let held: [Injection] = [.key(227, true), .key(4, true), .button(.primary, true)]
        let flushed = held + [.button(.primary, false), .key(4, false), .key(227, false)]
        var intent = ViewerReturn()
        let endpoint = ViewerReturn.Endpoint(
            address: direct == nil ? LAN.loopbackOnly.address : "p2p", port: port, viewer: phone, host: mac)
        for cycle in 0...9 {
            let rx = try Trace()
            let transport = try await direct?.connect()
            let viewer = try Receiver(
                host: endpoint.address, port: port, identity: direct == nil ? b : nil, peer: mac,
                trace: rx, direct: transport, offersInput: true, viaOverlay: direct == nil,
                deviceAudio: false, resuming: intent.generation)
            defer { viewer.stop() }
            let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] packet in
                viewer?.send(packet.kind, id: packet.id, body: packet.body) ?? false
            }
            viewer.onStop = { _ in remote.invalidate() }
            viewer.onView = { remote.setGeometry($0.generation) }
            viewer.onControl = { packet in
                try remote.receive(packet)
                if packet.kind == .grant || packet.kind == .pausedGrant {
                    var bytes = Reader(packet.body)
                    let token = try bytes.read(UInt64.self)
                    #expect(grants.withLock { $0.insert(token).inserted })
                }
            }
            viewer.start()
            try await until("mapped frame \(cycle)") { host.viewer?.controlDisplay == 1 && rx.total(.decoded) > 0 }
            intent.connected(endpoint, generation: viewer.sharingGeneration)
            let bridge = try #require(control.snapshot)
            if cycle == 0 || cycle >= 7 {
                try await Task.sleep(for: .milliseconds(140))
                #expect(!remote.interactive && !bridge.interactive && !host.keepsInteractive)
                #expect(!remote.setInputEnabled(true) && !remote.hostInteractiveAuthorized)
                try bridge.enableFromLocalAction()
            }
            if cycle == 1 {
                try await until("paused return") { remote.canToggle && bridge.hostInteractiveAuthorized }
                #expect(!remote.interactive && !bridge.interactive && host.keepsInteractive)
                try #require(remote.setInputEnabled(true))
            }
            try await until("grant \(cycle)") { remote.interactive && bridge.interactive }
            #expect(host.keepsInteractive)
            func hold() async throws {
                sink.events.withLock { $0 = [] }
                try #require(remote.submit(.key(227, true)))
                try #require(remote.submit(.key(4, true)))
                try #require(remote.submit(.button(.primary, true)))
                try await until("down") { sink.events.snapshot == held }
            }
            if cycle == 0 {
                try await until("toggle negotiation") { remote.canToggle }
                #expect(rx.features.pipeline.datagrams == (direct != nil))
                for _ in 1...5 {
                    try await hold()
                    try #require(remote.setInputEnabled(false))
                    #expect(!remote.interactive && !remote.submit(.key(4, true)))
                    try await until("reverse release") { !bridge.interactive && sink.events.snapshot == flushed }
                    #expect(remote.hostInteractiveAuthorized && bridge.hostInteractiveAuthorized && host.keepsInteractive)
                    try #require(remote.setInputEnabled(true))
                    try await until("resume") { bridge.interactive && remote.interactive }
                    #expect(grants.snapshot.count == 1)
                }
                try await hold()
                try #require(remote.setInputEnabled(false))
                try await until("pause before switching") { !bridge.interactive && sink.events.snapshot == flushed }
                try #require(viewer.selectDisplay(2))
                try await until("new mapping and fresh grant") {
                    host.viewer?.controlDisplay == 2 && targets.snapshot.last == 2 && remote.canToggle && grants.snapshot.count == 2
                }
                #expect(sink.events.snapshot == flushed)
                #expect(grants.snapshot.count == 2 && !bridge.interactive && !remote.interactive)
            }
            if cycle > 0 { try await hold() }
            switch cycle {
            case 6: // Manual reconnect also restored the lease. End it locally.
                bridge.revoke(.local)
                try await until("View Only") { !remote.hostInteractiveAuthorized && !host.keepsInteractive }
                #expect(!remote.setInputEnabled(true) && !bridge.hostInteractiveAuthorized)
                #expect(sink.events.snapshot == flushed)
            case 7:
                try bridge.keepAcrossReconnects(false)
                #expect(!host.keepsInteractive && remote.interactive)
            case 8:
                permitted.withLock { $0 = false }
                try await until("permission cutoff") { !bridge.interactive && !host.keepsInteractive }
                permitted.withLock { $0 = true }
            case 9:
                host.stop()
                #expect(!bridge.interactive && !host.keepsInteractive && sink.events.snapshot == flushed)
                return
            default: break
            }
            if cycle < 5 { intent.suspend() } else { intent.cancel() }
            remote.invalidate()
            viewer.stop()
            try await until("ledger drain \(cycle)") { host.phase == .waiting }
            #expect(sink.events.snapshot == flushed)
            #expect(!bridge.interactive && !remote.interactive)
            #expect(host.keepsInteractive == (cycle < 6))
            if cycle < 5 { #expect(intent.resume() == endpoint) }
        }
    }
    #endif

    @Test @MainActor func armedViewerCycles() async throws {
        try await checkViewerCycles(nil)
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func irohArmedViewerCycles() async throws {
        try await checkViewerCycles(PairedSockets.make())
    }

    @MainActor private func checkViewerCycles(_ direct: PairedSockets?) async throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec(width: 960, height: 540)
        let counts = Locked(TrackedCapture.Counts())
        let macPin = direct?.host.pin ?? a.pin
        let phonePin = direct?.viewer.pin ?? b.pin
        let host: ArmedHost
        if let direct {
            host = try await ArmedHost(direct: direct.listen())
        } else {
            host = try ArmedHost(lan: .loopbackOnly, port: 0, identity: a, peer: b.pin)
        }
        defer { host.stop() }
        let authority = Locked<InputAuthority?>(nil)
        let lateSender = Locked<RemoteController?>(nil)
        let lateSent = Locked(false)
        let reports = Locked<Trace?>(nil)
        let sessions = Locked(Set<UInt64>())
        var waits = 0
        host.onWaiting = { waits += 1 }
        host.start { arm in
            let tx = try Trace()
            let pub = try Publisher(
                source: TrackedCapture(spec, trace: tx, counts: counts),
                spec: spec, lan: direct == nil ? .loopbackOnly : nil, identity: direct == nil ? a : nil,
                peer: phonePin, trace: tx, sharing: arm)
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
            pub.onStop = { _ in
                authority.snapshot?.revoke(.disconnect, terminal: true)
                guard let remote = lateSender.snapshot else { return }
                // A viewer key can arrive during local teardown before the
                // host sends endSharing. Deliberately widen this race window.
                #expect(authority.snapshot?.held == 0)
                let sent = remote.submit(.key(5, true))
                lateSent.withLock { $0 = sent }
                Thread.sleep(forTimeInterval: 0.075)
            }
            return pub
        }
        try await until("bind") { host.port != nil }
        let port = try #require(host.port)
        let endpoint = ViewerReturn.Endpoint(
            address: direct == nil ? LAN.loopbackOnly.address : "p2p", port: port,
            viewer: phonePin, host: macPin)
        var intent = ViewerReturn()
        #expect(counts.snapshot.starts == 0)
        // Initial connection, five automatic returns, one timeout retry, then a manual connection.
        for cycle in 0...7 {
            let rx = try Trace()
            let transport = try await direct?.connect()
            let viewer = try Receiver(
                host: endpoint.address, port: port, identity: direct == nil ? b : nil, peer: macPin,
                trace: rx, direct: transport, offersInput: true, viaOverlay: direct == nil, deviceAudio: false,
                resuming: intent.generation)
            let stereo = Locked(false)
            viewer.audio?.onDecoded = { _, block in
                let data = block.interleaved
                let channels = stride(from: 0, to: data.count, by: 2)
                if channels.contains(where: {
                    abs(data[$0]) > 0.01 && abs(data[$0 + 1]) > 0.01 && abs(data[$0] - data[$0 + 1]) > 0.01
                }) {
                    stereo.withLock { $0 = true }
                }
            }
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
            if direct != nil {
                try await until("decoded stereo and selected path") {
                    stereo.snapshot && rx.features.path.transport != nil && tx.features.path.transport != nil
                }
                for path in [try #require(rx.features.path.transport), try #require(tx.features.path.transport)] {
                    #expect(path.route != TransportRoute.relay && path.route != TransportRoute.customRelay)
                    #expect(path.minimumMS > 0)
                    #expect(path.rttMS >= path.minimumMS)
                    #expect(path.queueMS >= 0)
                }
                #expect(viewer.hardware == true && pub.hardware == true)
                #expect(viewer.isDirect && pub.path.measured)
                viewer.notifyNetworkChange()
            }
            #expect(viewer.sharingGeneration == host.generation)
            #expect(viewer.negotiated.contains([.audioOpusV1, .sessionStateV1, .feedbackStreamV1]))
            #expect(!remote.interactive && ledger.held == 0 && ledger.permission == .viewOnly)
            #expect(!viewer.clipboard.consent.enabled && !pub.clipboard.consent.active)
            intent.connected(endpoint, generation: viewer.sharingGeneration)
            let text = Locked(false)
            viewer.clipboard.observe(
                change: { _ in }, delivery: { value, _ in text.withLock { $0 = value == "sample" } })
            #expect(!pub.clipboard.send("sample", types: []))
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
                lateSender.withLock { $0 = remote }
                host.stop()
                #expect(lateSent.snapshot)
                #expect(ledger.held == 0 && ledger.releaseFailures == 0 && host.phase == .stopped)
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
        let next: ArmedHost
        if let direct {
            try await Task.sleep(for: .milliseconds(450))
            next = try await ArmedHost(direct: direct.listen())
        } else {
            next = try ArmedHost(lan: .loopbackOnly, port: port, identity: a, peer: b.pin)
        }
        defer { next.stop() }
        next.start { arm in
            let trace = try Trace()
            return try Publisher(
                source: TrackedCapture(spec, trace: trace, counts: counts), spec: spec,
                lan: direct == nil ? .loopbackOnly : nil, identity: direct == nil ? a : nil, peer: phonePin,
                trace: trace, sharing: arm)
        }
        try await until("port reuse") { next.port == port }
        let last = try await direct?.connect()
        let stale = try Receiver(
            host: endpoint.address, port: port, identity: direct == nil ? b : nil, peer: macPin, trace: Trace(),
            direct: last, deviceAudio: false,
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
