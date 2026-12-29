import Foundation
import InputCore
import MediaCore
import SharedProtocol
import TransportCore

/// Test rig only. No Keychain, TCC, live display or input injection.
public final class LoopPair {
    private let host: QUICHost
    public let client: QUICLink
    public let server = Locked<QUICLink?>(nil)
    public let session = nonce()
    public let trace: Trace
    private let receivedHello = DispatchSemaphore(value: 0), helloResult = Locked(false)
    private let closed = DispatchSemaphore(value: 0)
    private let response = DispatchSemaphore(value: 0)
    private let failure = Locked<String?>(nil)
    public var clientPacket: ((Packet) throws -> Void)?
    public var serverPacket: ((Packet) throws -> Void)?
    public let clock = Locked<ClockSample?>(nil)
    public enum Mode { case valid, wrongClient, wrongServer }
    public init(_ mode: Mode = .valid, trace: Trace, requestedPort: UInt16 = 0) throws {
        self.trace = trace
        let hostStore = Enrollment.inMemory()
        let phoneStore = Enrollment.inMemory()
        let firstHost = try hostStore.identity()
        let firstPhone = try phoneStore.identity()
        try hostStore.pair(firstPhone.pin)
        try phoneStore.pair(firstHost.pin)
        let a = try hostStore.identity()
        let b = try phoneStore.identity()
        guard let savedViewer = try hostStore.savedPeer(), let savedHost = try phoneStore.savedPeer(),
            savedHost == a.pin, savedViewer == b.pin
        else { throw CheckError("in-memory enrollment round trip") }
        let different = try DeviceIdentity.ephemeral()
        let parsed = try Fingerprint(a.pin.display)
        try require(parsed == a.pin && parsed != b.pin, "identity fingerprint")
        host = try QUICHost(
            lan: .loopbackOnly, port: requestedPort, identity: a,
            peer: mode == .wrongClient ? different.pin : savedViewer)
        let port = Locked<UInt16?>(nil)
        let bound = DispatchSemaphore(value: 0)
        host.onReady = { v in
            port.withLock { $0 = v }
            bound.signal()
        }
        host.onFailure = { _ in bound.signal() }
        host.start()
        guard bound.wait(timeout: .now() + 4) == .success, let number = port.snapshot else {
            throw CheckError("Loopback listener unavailable")
        }
        try require(requestedPort == 0 || requestedPort == number, "explicit port ignored")
        client = try QUICLink.client(
            host: LAN.loopbackOnly.address, port: number, identity: b,
            peer: mode == .wrongServer ? different.pin : savedHost)
        host.onAccept = { [weak self] link in
            guard let self else {
                link.close()
                return
            }
            self.server.withLock { $0 = link }
            link.onPacket = { [weak self] p in try self?.fromViewer(p) }
            link.onClose = { [weak self] why in self?.failed("server \(why)") }
            link.start()
        }
        client.onReady = { [weak self] in
            guard let self else { return }
            do {
                self.client.send(try Packet(.hello, session: self.session, id: 1, body: Capabilities.viewer.wire))
            } catch { self.failed("hello") }
        }
        client.onPacket = { [weak self] p in try self?.fromHost(p) }
        client.onClose = { [weak self] why in self?.failed("client \(why)") }
        client.start()
        if mode == .valid {
            guard receivedHello.wait(timeout: .now() + 8) == .success, helloResult.snapshot else {
                throw CheckError("Authenticated client not admitted. \(failure.snapshot ?? "timeout")")
            }
            let t1 = Mono.ns
            client.send(try Packet(.probe, session: session, id: t1, body: words(t1)))
            guard response.wait(timeout: .now() + 3) == .success, clock.snapshot != nil else {
                throw CheckError("Clock probe \(failure.snapshot ?? "timeout")")
            }
        } else {
            guard closed.wait(timeout: .now() + 8) == .success, !helloResult.snapshot,
                let reason = failure.snapshot, !reason.contains("timeout")
            else { throw CheckError("Unauthenticated peer was admitted or timed out") }
            print("rejected \(mode) (\(reason))")
        }
    }
    private func failed(_ reason: String) {
        failure.withLock { if $0 == nil { $0 = reason } }
        receivedHello.signal()
        closed.signal()
        response.signal()
    }
    private func fromViewer(_ packet: Packet) throws {
        guard packet.session == session else { throw Fault.stale }
        switch packet.kind {
        case .hello:
            _ = try Capabilities(wire: packet.body)
            helloResult.withLock { $0 = true }
            receivedHello.signal()
        case .probe:
            let t2 = Mono.ns
            var r = Reader(packet.body)
            let t1 = try r.read(UInt64.self)
            server.snapshot?.send(try Packet(.echo, session: session, id: packet.id, body: words(t1, t2, Mono.ns)))
        default: try serverPacket?(packet)
        }
    }
    private func fromHost(_ packet: Packet) throws {
        guard packet.session == session else { throw Fault.stale }
        if packet.kind == .echo {
            let t4 = Mono.ns
            var r = Reader(packet.body)
            let sample = try ClockSample(r.read(UInt64.self), r.read(UInt64.self), r.read(UInt64.self), t4)
            clock.withLock { $0 = sample }
            response.signal()
        } else {
            try clientPacket?(packet)
        }
    }
    public func stop() {
        client.close()
        host.stop()
    }
    public func teardown() throws {
        let link = server.snapshot
        stop()
        try require(
            client.isClosed && client.pendingBytes == 0 && link?.isClosed != false && (link?.pendingBytes ?? 0) == 0,
            "stream teardown")
    }
    deinit { stop() }
}

public enum NetworkChecks {
    public static func enrollment() throws {
        let store = Enrollment.inMemory()
        let device = try store.identity()
        let peer = try DeviceIdentity.ephemeral()
        let replacement = try DeviceIdentity.ephemeral()
        let start = try store.savedPeer()
        try require(start == nil, "new enrollment is empty")
        try store.pair(peer.pin)
        try mustReject("silent pairing replacement") { try store.pair(replacement.pin) }
        let retained = try store.savedPeer()
        try require(retained == peer.pin, "existing peer unchanged")
        try store.forget()
        try store.forget()
        let removed = try store.savedPeer()
        let untouched = try store.identity()
        try require(removed == nil && untouched.pin == device.pin, "remove only the peer")
        try store.pair(replacement.pin)
        try store.resetLocalIdentity()
        let renewed = try store.identity()
        let cleared = try store.savedPeer()
        try require(renewed.pin != device.pin && cleared == nil, "explicit reset clears pairing and rotates identity")
        for raw in ["", String(repeating: "A", count: 31), String(repeating: "g", count: 32), peer.pin.display + "0"] {
            try mustReject("malformed device code") { _ = try Fingerprint(raw) }
        }
        let normalized = try Fingerprint(peer.pin.display.lowercased().replacingOccurrences(of: " ", with: "-"))
        try require(normalized == peer.pin, "group separators")
        print("In-memory identity reload, single-peer enrollment, removal, rotation and code checks passed")
    }

    public static func framing() throws {
        let c = try ClockSample(100, 120, 140, 150)
        try require(c.offsetNS == 5 && c.rttNS == 30, "four timestamp offset")
        try mustReject("negative RTT") { _ = try ClockSample(1, 2, 40, 20) }
        for s in ["203.0.113.8", "host.local", "127.0.0.2", "::1", "127.1", "0.0.0.0", "127.0.0.1:99"] {
            try require(!LAN.loopbackOnly.allows(s), "loopback policy")
        }
        let packet = try Packet(.hello, session: 1, id: 1, body: Capabilities.viewer.wire)
        let valid = packet.encoded
        let golden = Data([
            0x4e, 0x56, 0x57, 0x31, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0, 15,
        ])
        try require(valid == golden, "hello protocol vector")
        try mustReject("wrong hello correlation") {
            _ = try Packet(.hello, session: 1, id: 2, body: Capabilities.viewer.wire)
        }
        try mustReject("wrong view correlation") {
            _ = try Packet(.view, session: 1, id: 9, body: Geometry(2, width: 1920, height: 1080).wire)
        }
        try mustReject("unmatched probe ID") { _ = try Packet(.probe, session: 1, id: 2, body: words(3)) }
        try mustReject("unmatched echo ID") { _ = try Packet(.echo, session: 1, id: 4, body: words(1, 2, 3)) }
        for split in 0...valid.count {
            var f = Framer()
            let first = try f.push(valid.prefix(split))
            let last = try f.push(valid.dropFirst(split) + valid)
            try require(first + last == [packet, packet], "fragment reassembly")
            try f.finish()
        }
        for i in [0, 1, 2, 3, 4, 5, 6, 7, 24, 25, 26, 27] {
            var damaged = valid
            damaged[i] = 255
            try mustReject("bad header") {
                var f = Framer()
                _ = try f.push(damaged)
                try f.finish()
            }
        }
        var seed: UInt64 = 2141
        for i in 0..<12_000 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            var mutation = valid
            let ix = Int(seed % UInt64(valid.count))
            mutation[ix] ^= UInt8(truncatingIfNeeded: seed >> 32)
            if i % 3 == 0 { mutation = mutation.prefix(i % valid.count) }
            var frame = Framer()
            do {
                let out = try frame.push(mutation)
                try frame.finish()
                for p in out {
                    try require(p.encoded == mutation, "framing symmetry")
                    _ = try? VideoConfig(wire: p.body)
                    _ = try? Geometry(wire: p.body)
                }
            } catch let error as Fault { _ = error }
            try require(frame.retained <= valid.count, "bounded framer")
            _ = try? AccessUnit(id: 1, sync: false, bytes: mutation, hevc: i % 2 == 0)
        }
        try mustReject("oversize chunk") {
            var f = Framer()
            _ = try f.push(Data(count: 65537))
        }
    }
    public static func outbox() throws {
        var out = OutboundMessages()
        func send(_ id: UInt64, _ action: RemoteAction, grant: UInt64 = 10) throws -> OutboundMessages.Admission {
            let packet = try action.message(session: 2, grant: grant, geometry: 99, event: id)
            return out.enqueue(packet)
        }
        let point = try ContentPoint(x: 0.2, y: 0.8, generation: 99)
        let first = try send(1, .absolute(point))
        try require(first == .schedule, "first update")
        for id in 2...1000 {
            let newer = try ContentPoint(x: Double(id) / 1000, y: 0.1, generation: 99)
            let decision = try send(UInt64(id), .absolute(newer))
            try require(decision == .merged && out.queued == 1, "latest absolute")
        }
        _ = try send(1001, .button(.primary, true))
        _ = try send(1002, .absolute(point))
        _ = try send(1003, .relative(5, -7))
        _ = try send(1004, .relative(6, -7))
        _ = try send(1005, .scroll(5, -7))
        _ = try send(1006, .scroll(10, -9), grant: 11)
        _ = try send(1007, .button(.primary, false))
        var ids = [UInt64]()
        while let item = out.next() {
            ids.append(item.packet.id)
            out.completed(bytes: item.size)
        }
        try require(
            ids == [1000, 1001, 1002, 1004, 1005, 1006, 1007] && out.count == 0 && out.bytes == 0,
            "motion and reliable barrier order")
        let p = try Packet(.probe, session: 7, id: 9, body: words(9))
        for _ in 0..<80 { _ = out.enqueue(p) }
        let over = out.enqueue(p)
        try require(over == .full && out.count == 80, "message cap")
        guard let inFlight = out.next() else { throw Fault.state }
        out.discardWaiting()
        try require(out.count == 1 && out.queued == 0 && out.bytes == inFlight.size, "cancel pending work")
        out.completed(bytes: inFlight.size)
        let large = try Packet(.picture, session: 2, id: 1, body: Data(count: AccessUnit.maxSize))
        _ = out.enqueue(large)
        let second = out.enqueue(large)
        try require(second == .full && out.count == 1, "byte cap includes header")
    }
    public static func loopback(frames: Int = 60, negative: Bool = true) throws {
        guard (1...3600).contains(frames) else { throw Fault.bounds }
        try framing()
        let trace = try Trace(retain: frames * 12)
        let link = try LoopPair(trace: trace)
        defer { link.stop() }
        guard let server = link.server.snapshot, let clock = link.clock.snapshot else { throw Fault.state }
        print("QUIC mTLS verified, RTT \(String(format:"%.3f",clock.rttNS/1e6)) ms")
        let video = try VideoSpec()
        let source = try SyntheticFrameSource(video)
        let encoder = try VideoEncoder(video)
        let ack = DispatchSemaphore(value: 0)
        let count = Locked(0)
        var decoder: VideoDecoder?
        link.clientPacket = { [weak link] p in
            guard let link else { throw Fault.closed }
            if p.kind == .config {
                let config = try VideoConfig(wire: p.body)
                decoder = try VideoDecoder(config)
                return
            }
            trace.mark(.f7, p.id)
            guard let decoder else { throw Fault.state }
            let (seq, unit) = try AccessUnit.unpack(p, hevc: false)
            trace.mark(.f8, p.id)
            let decoded = try decoder.decode(unit)
            trace.mark(.f9, p.id)
            let ids = try Fidelity.readIDs(decoded.pixel)
            guard ids.frame == unit.id, seq == p.id, seq == count.snapshot + 1, ids.patchMax <= 16 else {
                throw Fault.validation
            }
            count.withLock { $0 += 1 }
            link.client.send(try Packet(.ack, session: link.session, id: p.id, body: Data([0])))
        }
        link.serverPacket = { p in
            guard p.kind == .ack else { throw Fault.state }
            ack.signal()
        }
        for index in 1...frames {
            try autoreleasepool {
                let id = UInt64(index)
                let unit = try encoder.encode(source.frame(id: id))
                if index == 1, let config = encoder.config {
                    server.send(try Packet(.config, session: link.session, id: id, body: config.wire))
                }
                trace.mark(.f5, id)
                server.send(try Packet(.picture, session: link.session, id: id, body: unit.payload(sequence: id))) {
                    trace.mark(.f6, id)
                }
                guard ack.wait(timeout: .now() + 3) == .success else { throw CheckError("media ACK frame \(index)") }
            }
        }
        try require(count.snapshot == frames && trace.total(.f7) == frames, "loopback frame count")
        try link.teardown()
        print("QUIC \(frames) / \(frames) verified; 12,000 bounded mutations; closed")
        if negative {
            try MissingIdentityCheck.run()
            for mode in [LoopPair.Mode.wrongClient, .wrongServer] {
                let pair = try LoopPair(mode, trace: trace)
                try pair.teardown()
            }
        }
    }
}
