#if canImport(Testing) && NEARVIEW_NATIVE_PEER
import Foundation
@testable import HostCore
import InputCore
import MediaCore
import NativePeer
import class NearviewCore.PeerKey
import struct NearviewCore.Peer
import SharedProtocol
import Testing
import TransportCore
@testable import Verification

/// Exercise the Android-facing Rust state machine over iroh. Decode its
/// MediaCodec buffers with VideoToolbox on the test Mac. There is no display
/// capture, Android hardware claim, speaker output or OS input in this test.
extension VerificationTests {
    private func mobilePeer() async throws -> (any DirectListener, PeerKey, Peer) {
        let engine = try #require(NativePeers.engine)
        let mac = try Enrollment.inMemory().peerKey(using: engine)
        let phone = PeerKey.generate()
        let offer = try mac.pairing(host: true, policy: "direct_only")
        let client = try phone.viewer(policy: "direct_only")
        let allowed: PeerTarget
        let paired: Peer
        do {
            defer {
                offer.shutdown()
                client.shutdown()
            }
            let code = try offer.issue()
            let dialing = Task.detached { try client.enroll(code: code.code, confirmed: code.pin.display) }
            let request = try offer.request()
            allowed = request.candidate
            try #require(request.current && allowed.pin.display == phone.fingerprint())
            try request.approve()
            paired = try await dialing.value
            try #require(paired.fingerprint == mac.pin.display)
        }
        return (try mac.listen(for: allowed, policy: "direct_only"), phone, paired)
    }

    private func lengthPrefixed(_ annexB: Data) throws -> Data {
        let delimiter = Data([0, 0, 0, 1])
        guard annexB.starts(with: delimiter) else { throw Fault.format }
        var result = Data()
        var position = 4
        while position < annexB.count {
            let end = annexB.range(of: delimiter, in: position..<annexB.count)?.lowerBound ?? annexB.count
            guard position < end else { throw Fault.malformed }
            withUnsafeBytes(of: UInt32(end - position).bigEndian) { result.append(contentsOf: $0) }
            result.append(annexB[position..<end])
            position = end + 4
        }
        return result
    }

    @Test @MainActor func irohSwiftHostAndNativeRustViewer() async throws {
        let (listener, phone, peer) = try await mobilePeer()
        let host = ArmedHost(direct: CellularListener(listener, datagrams: true, hostOnly: true))
        defer { host.stop() }
        let spec = try VideoSpec(width: 960, height: 540)
        let active = Locked<InputAuthority?>(nil)
        let samples = Locked<Trace?>(nil)
        let sink = PanelSink()
        let withheld = Locked<Int?>(nil)
        host.start { arm in
            let trace = try Trace(retain: 12_000)
            samples.withLock { $0 = trace }
            let source = try ToneSource(video: SyntheticFrameSource(spec, trace: trace))
            let pub = try Publisher(
                source: source, spec: spec, lan: nil, identity: nil, peer: listener.peer,
                trace: trace, sharing: arm)
            pub.onViewing = { [weak pub] session in
                guard let pub else { return }
                let ledger = try? InputAuthority(
                    session: session, geometry: pub.geometry.generation, injector: sink, trace: trace)
                active.withLock { $0 = ledger }
            }
            // This harness uses the authority directly. Publish the same
            // accepted movement counts as HostControl, on both lanes.
            pub.onControl = { [weak pub] packet in
                if active.snapshot?.receive(packet, now: Mono.ns, permitted: true,
                                            trackpadEnabled: pub?.supportsTrackpad == true) == true,
                   PointerMove(packet: packet, barrier: 0) != nil {
                    trace.features.pipeline.pointer()
                }
            }
            pub.onPointer = { move in
                if withheld.withLock({ count in
                    guard let n = count else { return false }
                    count = n + 1
                    return true
                }) { return }
                guard let ledger = active.snapshot,
                      let packet = try? move.motion(session: ledger.session, geometry: ledger.geometry) else { return }
                if ledger.receive(packet, now: Mono.ns, permitted: true, after: move.barrier) {
                    trace.features.pipeline.pointer()
                }
            }
            pub.onTick = { [weak pub] now in
                if let p = active.snapshot?.tick(now: now, localConsent: true, permitted: true) {
                    try? pub?.send(p.kind, id: p.id, body: p.body)
                }
            }
            pub.onStop = { _ in active.snapshot?.revoke(.disconnect, terminal: true) }
            return pub
        }
        let generation = host.generation
        for cycle in 0...3 {
            // Preserve all three lossy datagram trials, then withhold
            // every datagram before application for a full reconnect.
            let blackhole = cycle == 3
            let steps = blackhole ? 150 : 60
            withheld.withLock { $0 = blackhole ? 0 : nil }
            active.withLock { $0 = nil }
            let node = try await Task.detached { try phone.viewer(policy: "direct_only") }.value
            defer { node.shutdown() }
            let session = try node.connect(
                peer: peer, hevc: false, audio: true, returning: cycle == 0 ? nil : generation)
            defer { session.stop(reason: .disconnect) }
            let deadline = Mono.ns + 7_000_000_000
            let audio = try OpusCodec(.decode)
            var video: VideoDecoder?
            var frames = 0
            var blocks: UInt32 = 0
            var stereo = false
            var connected = false
            var measured = false
            var observed = [String: Int]()
            var approved = false
            var pressed = false
            var authorized: UInt64?
            var sent = 0, datagrams = false, negotiated = false, peakApplied = 0
            var start: UInt64 = 0
            while !pressed || active.snapshot?.held != 1 {
                if let epoch = authorized, !pressed, Mono.ns >= start + UInt64(sent) * 1_000_000_000 / 60 {
                    if sent < steps {
                        try session.pointerDelta(epoch: epoch, dx: 1, dy: -1, scroll: false)
                        sent += 1
                    } else {
                        try #require(session.trackpadHost() == "macos")
                        // The last pointer barrier must precede the new reliable
                        // gesture. Leave the drag held to verify disconnect cleanup.
                        try session.trackpadInput(epoch: epoch, payload: Data([7, 1, 3]))
                        if cycle.isMultiple(of: 2) {
                            try session.trackpadInput(epoch: epoch, payload: Data([7, 1, 5, 1]))
                        } else {
                            try session.modifier(epoch: epoch, usage: 227, down: true)
                        }
                        pressed = true
                    }
                }
                guard Mono.ns < deadline else {
                    throw CheckError(
                        "Rust viewer timed out in cycle \(cycle). Frames \(frames), Opus \(blocks), routes \(observed), approved \(approved)"
                    )
                }
                guard let event = try session.poll(timeoutMs: 0) else {
                    try await Task.sleep(for: .milliseconds(1))
                    continue
                }
                switch event {
                case .connected(let width, let height, let sharing, let hasAudio, _):
                    try #require(width == 960 && height == 540 && sharing == generation && hasAudio)
                    connected = true
                    try session.offerQuality(preset: 1)
                    node.notifyNetworkChange()
                case .configure(let display, let hevc, _, _, _, _, let sps, let pps):
                    try #require(display != 0)
                    try #require(!hevc && sps.count > 4 && pps.count > 4)
                    video = try VideoDecoder(
                        VideoConfig(
                            spec: spec, parameterSets: [Data(sps.dropFirst(4)), Data(pps.dropFirst(4))]))
                case .video(let id, let sync, let annexB):
                    let decoder = try #require(video)
                    let unit = try AccessUnit(id: id, sync: sync, bytes: lengthPrefixed(annexB), hevc: false)
                    _ = try decoder.decode(unit)
                    try #require(decoder.hardware == true)
                    frames += 1
                    try session.videoResult(id: id, accepted: true, thermal: 0)
                case .audio(let sequence, let reset, let opus):
                    if reset { audio.reset() }
                    let pcm = try audio.decode(OpusPacket(sequence: sequence, timestamp: Mono.ns, data: opus))
                        .interleaved
                    blocks += 1
                    if stride(from: 0, to: pcm.count, by: 2).contains(where: {
                        abs(pcm[$0]) > 0.01 && abs(pcm[$0 + 1]) > 0.01 && abs(pcm[$0] - pcm[$0 + 1]) > 0.01
                    }) {
                        stereo = true
                    }
                    try session.audioResult(accepted: true, depthMs: 10, decoded: blocks)
                case .path(let wan, _, let sample, let codec, _, let target):
                    if let codec { try #require(!codec) }
                    if let target { try #require((1000...30_000).contains(target)) }
                    guard let sample else {
                        observed["pending", default: 0] += 1
                        continue
                    }
                    let route: String
                    switch sample.route {
                    case .lan: route = "lan"
                    case .direct:
                        route = "direct"
                        try #require(wan)
                    case .relay, .customRelay: throw CheckError("Direct-only viewer selected a relay")
                    }
                    observed[route, default: 0] += 1
                    // A re-probe can choose a different reachable IP path.
                    try #require(sample.minimumMs > 0 && sample.rttMs >= sample.minimumMs)
                    try #require(sample.queueMs >= 0 && (0...1).contains(sample.loss))
                    measured = true
                case .access(let epoch, _, false, true) where epoch != 0 && authorized == nil:
                    try #require(approved)
                    start = Mono.ns
                    authorized = epoch
                case .pipeline(let lane, let count, _, _, _, _, let hz):
                    negotiated = negotiated || lane
                    datagrams = lane
                    peakApplied = max(peakApplied, Int(hz))
                    #expect(count <= 1)
                case .access, .cursor: break
                case .ended: throw CheckError("Native viewer disconnected before input")
                default: throw Fault.unsupported
                }
                if !approved, connected, frames >= 4, blocks >= 8, stereo, measured,
                    let pub = host.viewer, let ledger = active.snapshot
                {
                    try #require(ledger.permission == .viewOnly && ledger.held == 0 && pub.hardware == true)
                    let grant = try ledger.enableLocally(now: Mono.ns, permitted: true)
                    try pub.send(grant.kind, id: grant.id, body: grant.body)
                    approved = true
                }
            }
            let ledger = try #require(active.snapshot)
            let trace = try #require(samples.snapshot)
            let events = trace.samples.filter { $0.stage == .i4 && ($0.event ?? 0) <= UInt64(steps) }.map(\.ns)
            let gaps = zip(events.dropFirst(), events).map { Double($0 - $1) / 1e6 }
            let maximum = try #require(gaps.max())
            let distance = sink.events.snapshot.reduce(0.0) { sum, action in
                if case .move(let x, _) = action { return sum + x }
                return sum
            }
            let window = trace.samples.sorted { $0.ns < $1.ns }
            var write: UInt64?
            var busy: UInt64 = 0
            let end = Mono.ns
            for record in window where record.stage == .f5 || record.stage == .f6 {
                let stamp = min(end, max(start, trace.origin + record.ns))
                if record.stage == .f5 {
                    #expect(write == nil)
                    write = stamp
                } else if let first = write {
                    busy += stamp - first
                    write = nil
                }
            }
            if let write { busy += end - write }
            let average = Double(busy) / Double(end - start)
            print("Rust viewer,", datagrams ? "Datagram," : "Stream,", "mean send frames", average,
                  "applied", events.count, "max gap ms", maximum)
            #expect(negotiated && peakApplied > 0)
            #expect(sink.events.snapshot.suffix(3).elementsEqual([
                .button(.secondary, true), .button(.secondary, false),
                cycle.isMultiple(of: 2) ? .button(.primary, true) : .key(227, true)]))
            if blackhole {
                let discarded = try #require(withheld.snapshot)
                #expect(!datagrams && (1..<steps).contains(discarded) && events.count >= 20)
            } else {
                #expect(datagrams && (32...54).contains(events.count) && maximum < 150)
            }
            #expect(average < 1 && frames >= 12 && distance == Double(cycle * 60 + steps))
            #expect(trace.samples.filter { $0.stage == .queue }.allSatisfy { ($0.count ?? 3) <= 2 })
            session.stop(reason: cycle == 0 ? .background : cycle == 1 ? .screenLock : .disconnect)
            while host.phase != .waiting {
                guard Mono.ns < deadline else { throw CheckError("Rust viewer failed to drain") }
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(ledger.held == 0 && ledger.releaseFailures == 0 && host.generation == generation)
        }
    }
}
#endif
