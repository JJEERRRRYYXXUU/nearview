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

/// An impairment belongs to the transport fixture, independent of the
/// permission state. Count applications on the reader that sets the deadline.
final class ApplicationACKDelay: Sendable {
    private let delayed = Locked<Int?>(nil)
    func start() { delayed.withLock { $0 = 0 } }
    var count: Int { delayed.snapshot ?? 0 }
    func apply(to data: Data) -> Bool {
        guard delayed.snapshot != nil,
            let h = try? Packet.parseHeader(data.prefix(Packet.header)), h.0 == .ack
        else { return false }
        delayed.withLock { $0 = ($0 ?? 0) + 1 }
        return true
    }
}

/// Propagation sits after a real authenticated iroh connection. Read ahead
/// so a 25 ms delay in each direction adds RTT without serializing frames.
/// Every fifth pointer update is lost. A reliable stream pays one extra
/// RTT for that update and preserves order, datagrams simply leave a hole.
private final class Transit: @unchecked Sendable {
    private let condition = NSCondition()
    private var fifo = [(at: UInt64, data: Data)]()
    private var started = false, closed = false
    func next(delay: UInt64, reliableLoss: Bool, slowACK: ApplicationACKDelay? = nil,
              read: @escaping @Sendable () throws -> Data) throws -> Data {
        condition.lock()
        if !started {
            started = true
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                defer { stop() }
                var moves = 0
                while let data = try? read() {
                    var at = Mono.ns + delay
                    if slowACK?.apply(to: data) == true {
                        // Delay application feedback only. Keep the actual
                        // QUIC path, video delivery and pointer lane unchanged.
                        at += 30_000_000
                    }
                    if reliableLoss, let header = try? Packet.parseHeader(data.prefix(Packet.header)), header.0 == .motion {
                        moves += 1
                        if moves.isMultiple(of: 5) { at += 50_000_000 }
                    }
                    condition.lock()
                    while !closed && fifo.count >= 16 { condition.wait() }
                    if closed { condition.unlock(); break }
                    fifo.append((at, data))
                    condition.broadcast()
                    condition.unlock()
                }
            }
        }
        while !closed && fifo.isEmpty { condition.wait() }
        guard !fifo.isEmpty else { condition.unlock(); throw Fault.closed }
        let item = fifo.removeFirst()
        condition.broadcast()
        condition.unlock()
        let now = Mono.ns
        if now < item.at {
            // Keep the simulated propagation delay on its monotonic deadline
            // even when the OS batches lower-priority thread wakeups.
            let signal = DispatchSemaphore(value: 0)
            let wake = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInitiated))
            wake.setEventHandler { signal.signal() }
            wake.activate()
            repeat {
                wake.schedule(deadline: .init(uptimeNanoseconds: item.at), leeway: .microseconds(100))
                signal.wait()
            } while Mono.ns < item.at
            wake.cancel()
        }
        return item.data
    }
    func stop() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }
}

final class Cellular: DirectTransport, @unchecked Sendable {
    let channel: any DirectTransport
    let supportsPointer: Bool
    let offered = Locked(0)
    let blackhole = Locked(false)
    let syncs = Locked([UInt64]())
    let pictureBytes = Locked([UInt64: Int]())
    let configs = Locked(0)
    let cursorPackets = Locked(0)
    let route: TransportRoute
    var peer: Fingerprint { channel.peer }
    private let lanes = (0..<5).map { _ in Transit() }
    private let hostOnly: Bool
    private let slowACK: ApplicationACKDelay?
    private var transitNS: UInt64 { hostOnly ? 50_000_000 : 25_000_000 }
    init(_ channel: any DirectTransport, datagrams: Bool, hostOnly: Bool = false,
         route: TransportRoute = .direct, slowACK: ApplicationACKDelay? = nil) {
        self.slowACK = slowACK
        self.route = route
        self.channel = channel
        self.hostOnly = hostOnly
        supportsPointer = datagrams && channel.supportsPointer
    }
    func read(lane: UInt8) throws -> Data {
        let data = try lanes[Int(lane)].next(
            delay: transitNS, reliableLoss: !supportsPointer && lane == 1, slowACK: slowACK
        ) { [channel] in
            try channel.read(lane: lane)
        }
        let (kind, _, id, _) = try Packet.parseHeader(data.prefix(Packet.header))
        switch kind {
        case .config: configs.withLock { $0 += 1 }
        case .cursor: cursorPackets.withLock { $0 += 1 }
        case .picture, .timedPicture:
            // Same sync bit validated by AccessUnit.unpackVideo in the real receiver.
            let payload = data.dropFirst(Packet.header + (kind == .picture ? 8 : 16))
            guard payload.count > 1 else { throw Fault.malformed }
            pictureBytes.withLock { $0[id] = payload.count - 1 }
            if payload.first == 1 {
                syncs.withLock { $0.append(id) }
            }
        default: break
        }
        return data
    }
    func readPointer() throws -> Data {
        try lanes[4].next(delay: transitNS, reliableLoss: false) { [channel, hostOnly, offered] in
            while true {
                let data = try channel.readPointer()
                if !hostOnly || !offered.withLock({ n in n += 1; return n.isMultiple(of: 5) }) { return data }
            }
        }
    }
    func sendPointer(_ bytes: Data) -> Bool {
        let id = offered.withLock { n in n += 1; return n }
        return blackhole.snapshot || id.isMultiple(of: 5) || channel.sendPointer(bytes)
    }
    func write(lane: UInt8, data: Data, kbps: UInt32) throws {
        try channel.write(lane: lane, data: data, kbps: kbps)
    }
    func finish(lane: UInt8) throws { try channel.finish(lane: lane) }
    func notifyNetworkChange() { channel.notifyNetworkChange() }
    func disconnect() {
        lanes.forEach { $0.stop() }
        channel.disconnect()
    }
    func sample() -> TransportSample? {
        TransportSample(route: route, rttMS: 50, minimumMS: 50, queueMS: 0, loss: 0.005)
    }
}

final class CellularListener: DirectListener {
    let base: any DirectListener
    let route: TransportRoute
    let datagrams: Bool
    let hostOnly: Bool
    let slowACK = ApplicationACKDelay()
    // The native Rust viewer owns its transport, so inject that test’s
    // entire 50 ms round trip at the host's receive boundary.
    init(_ base: any DirectListener, datagrams: Bool, hostOnly: Bool = false, route: TransportRoute = .direct) {
        self.route = route
        self.base = base
        self.datagrams = datagrams
        self.hostOnly = hostOnly
    }
    var peer: Fingerprint { base.peer }
    func accept() throws -> any DirectTransport {
        try Cellular(base.accept(), datagrams: datagrams, hostOnly: hostOnly, route: route, slowACK: slowACK)
    }
    func stopAdmission() { base.stopAdmission() }
    func shutdown() { base.shutdown() }
}

final class MovingDesktop: ResizableSource {
    let source: SyntheticFrameSource
    let backingSize: PixelSize
    var cursor: FrameCursor { source.cursor }
    init(_ spec: VideoSpec, trace: Trace) throws {
        backingSize = try PixelSize(spec.width, spec.height)
        source = try SyntheticFrameSource(spec, trace: trace)
    }
    func resize(_ spec: VideoSpec) async throws {
        guard spec.width == backingSize.width, spec.height == backingSize.height else { throw Fault.format }
    }
    func resumeVideo() {}
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        try await source.start(deliver: deliver, failure: failure)
    }
    func stop() async { await source.stop() }
}

extension VerificationTests {
    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func liveCellularPointerAndVideo() async throws {
        let direct = try await PairedSockets.make()
        for datagrams in [true, false] {
            try await cellular(direct, datagrams: datagrams)
        }
    }

    @MainActor private func cellular(_ direct: PairedSockets, datagrams: Bool) async throws {
        let host = try await ArmedHost(direct: CellularListener(direct.listen(), datagrams: datagrams))
        defer { host.stop() }
        let tx = try Trace(retain: 16_000, metrics: SessionMetrics())
        let rx = try Trace(retain: 16_000, metrics: SessionMetrics())
        let spec = try VideoSpec(width: 2476, height: 1600, fps: 60, mbps: 20, preset: .hevcRealtime)
        let desktop = try MovingDesktop(spec, trace: tx)
        let initial = try desktop.backingSize.spec(like: spec, quality: nil)
        let control = Locked<HostControl?>(nil), sink = PanelSink()
        host.start { arm in
            let pub = try Publisher(source: desktop, spec: initial, lan: nil, identity: nil,
                                    peer: direct.viewer.pin, trace: tx, sharing: arm)
            let bridge = HostControl(publisher: pub, display: 1, trace: tx,
                environment: .init(local: { true }, console: { true }, capture: { true }, permitted: { true },
                                   make: { _, _ in sink }))
            control.withLock { $0 = bridge }
            pub.onStop = { reason in
                if reason != .closed { print("Cellular publisher", reason.rawValue) }
                bridge.shutdown(.disconnect)
            }
            return pub
        }
        try await until("cellular listen") { host.port != nil }
        let channel = try await Cellular(direct.connect(), datagrams: datagrams)
        let viewer = try Receiver(peer: direct.host.pin, trace: rx, direct: channel, offersInput: true,
                                  deviceAudio: false, preferredQuality: .sharpText)
        defer { viewer.stop() }
        let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] packet in
            viewer?.send(packet.kind, id: packet.id, body: packet.body) ?? false
        }
        let widths = Locked([(time: UInt64, pixels: Int)]())
        viewer.onStop = { reason in
            if reason != .closed { print("Cellular viewer", reason.rawValue) }
            remote.invalidate()
        }
        viewer.onView = { remote.setGeometry($0.generation) }
        viewer.onControl = { try remote.receive($0) }
        viewer.onFrame = { [weak viewer] _ in
            _ = viewer?.mailbox.pop()
            if let width = viewer?.videoSpec?.width {
                widths.withLock { if $0.last?.pixels != width { $0.append((Mono.ns, width)) } }
            }
        }
        viewer.start()
        try await until("native frame") {
            host.viewer?.waitingForPicture == false && viewer.clock != nil && rx.total(.decoded) >= 3
        }
        let bridge = try #require(control.snapshot)
        try bridge.enableFromLocalAction()
        try await until("cellular grant") { remote.interactive }
        let publisher = try #require(host.viewer)
        let generation = publisher.geometry.generation
        try #require(remote.submit(.button(.primary, true)))
        let start = Mono.ns
        let ticks = 120
        var hertz = 0
        for n in 1...ticks {
            let next = start + UInt64(n) * 1_000_000_000 / 60
            let now = Mono.ns
            if next > now { try await Task.sleep(nanoseconds: next - now) }
            remote.delta(x: 1, y: -1)
            if n == 100 { hertz = tx.features.pipeline.peer?.pointerHz ?? 0 }
        }
        let end = Mono.ns
        desktop.source.freeze(true)
        try #require(remote.submit(.button(.primary, false)))
        try #require(remote.sequence([.key(225, true), .key(225, false)]))
        try await until("reliable edges") { sink.events.snapshot.last == .key(225, false) }
        try await until("native still") {
            viewer.videoSpec?.width == spec.width && [.skipped, .refined].contains(viewer.quality?.detail) && publisher.pending == 0
        }
        #expect(remote.interactive && publisher.geometry.generation == generation)
        let events = sink.events.snapshot
        var distance = 0.0
        let edges = events.filter {
            if case .move(let x, _) = $0 { distance += x; return false }
            return true
        }
        #expect(distance == Double(ticks))
        #expect(edges == [.button(.primary, true), .button(.primary, false), .key(225, true), .key(225, false)])
        #expect(events.last == .key(225, false))

        // F5 to F6 measures writes, independently of feedback in flight.
        let txSamples = tx.samples.sorted { $0.ns < $1.ns }
        let rxSamples = rx.samples
        var depth = 0, peak = 0, last = start
        var area: UInt64 = 0
        for sample in txSamples where sample.stage == .f5 || sample.stage == .f6 {
            let at = min(end, max(start, tx.origin + sample.ns))
            area += UInt64(max(0, depth)) * (at - last)
            last = at
            depth += sample.stage == .f5 ? 1 : -1
            peak = max(depth, peak)
        }
        let mean = Double(area) / Double(end - start)
        let outstanding = txSamples.filter { $0.stage == .queue }.compactMap(\.count).max() ?? 0
        #expect(peak == 1 && depth == 0 && mean < 1)
        #expect(outstanding <= 2)
        let writes = txSamples.filter { $0.stage == .f5 && (start...end).contains(tx.origin + $0.ns) }
        #expect(writes.count >= 12)
        let times = txSamples.filter {
            $0.stage == .i4 && (2...UInt64(ticks + 1)).contains($0.event ?? 0)
        }.map { tx.origin + $0.ns }
        let gaps = zip(times.dropFirst(), times).map { Double($0 - $1) / 1e6 }.sorted()
        let probes = rxSamples.filter { $0.stage == .probe }.compactMap(\.count).sorted()
        let rtt = Double(try #require(probes.dropFirst(probes.count / 2).first)) / 1000
        #expect((48...130).contains(rtt))
        let worst = try #require(gaps.last)
        let p95 = gaps[(gaps.count - 1) * 95 / 100]
        #expect(times.count > ticks / 2 && worst < 200)
        #expect((40...65).contains(hertz))
        if datagrams {
            #expect(channel.offered.snapshot == ticks)
            #expect(p95 < 50)
            #expect(widths.snapshot.allSatisfy { $0.pixels == spec.width })
            #expect(tx.total(.refined) > 0 || publisher.targetKbps < 3000)
        }
        let lane = datagrams ? "Datagram" : "Stream"
        let sizes = widths.snapshot.map(\.pixels)
        let restored = widths.snapshot.last?.time ?? 0
        let refined = txSamples.last { $0.stage == .refined }?.frame
        let still = rxSamples.last { $0.stage == .f9 && $0.frame == refined }.map { $0.ns + rx.origin } ?? 0
        #expect(sizes.first == spec.width && sizes.last == spec.width)
        if refined != nil { #expect(still > restored) }
        let after = { (t: UInt64) in Double(t - min(end, t)) / 1e6 }
        print("Cellular", lane, "RTT", rtt, "queue mean", mean, "peak", peak, "outstanding", outstanding, "writes", writes.count,
              "reported Hz", hertz, "applied", times.count,
              "gap p95/max ms", p95, worst, "widths", sizes, "restore/refine ms", after(restored), after(still))
        #expect(rx.features.pipeline.datagrams == datagrams)
        #expect(tx.features.pipeline.datagrams == datagrams)
        #expect(rx.features.pipeline.peer?.codecUS ?? 0 > 0)
        #expect(tx.features.pipeline.peer?.codecUS ?? 0 > 0)
    }
}
#endif
