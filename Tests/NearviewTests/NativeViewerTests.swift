#if canImport(Testing) && NEARVIEW_NATIVE_PEER
import Foundation
import HostCore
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
        let host = ArmedHost(direct: listener)
        defer { host.stop() }
        let spec = try VideoSpec(width: 960, height: 540)
        let active = Locked<InputAuthority?>(nil)
        host.start { arm in
            let trace = try Trace()
            let source = try ToneSource(video: SyntheticFrameSource(spec, trace: trace))
            let pub = try Publisher(
                source: source, spec: spec, lan: nil, identity: nil, peer: listener.peer,
                trace: trace, sharing: arm)
            pub.onViewing = { [weak pub] session in
                guard let pub else { return }
                let ledger = try? InputAuthority(
                    session: session, geometry: pub.geometry.generation, injector: MockInputInjector(), trace: trace)
                active.withLock { $0 = ledger }
            }
            pub.onControl = { _ = active.snapshot?.receive($0, now: Mono.ns, permitted: true) }
            pub.onStop = { _ in active.snapshot?.revoke(.disconnect, terminal: true) }
            return pub
        }
        let generation = host.generation
        for cycle in 0...2 {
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
            while !pressed || active.snapshot?.held != 1 {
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
                case .access(let epoch, _) where epoch != 0 && !pressed:
                    try #require(approved)
                    try session.modifier(epoch: epoch, usage: 227, down: true)
                    pressed = true
                case .access: break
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
