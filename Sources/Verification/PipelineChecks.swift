#if os(macOS)
import Foundation
import ClientCore
import HostCore
import MediaCore
import SharedProtocol
import TransportCore

public enum PipelineChecks {
    public static func rejectedSetup() throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec()
        let source = try SyntheticFrameSource(spec)
        do {
            _ = try Receiver(host: LAN.loopbackOnly.address, port: 0, identity: a, peer: b.pin, trace: Trace())
            throw CheckError("invalid port accepted")
        } catch Fault.bounds {}
        do {
            _ = try Publisher(
                source: source, spec: spec, lan: .loopbackOnly, port: 0,
                identity: b, peer: a.pin, trace: Trace(), advertise: true)
            throw CheckError("loopback advertisement accepted")
        } catch Fault.unauthorized {}
    }
    public static func explicitPort() throws {
        // Use the real host port but only bind loopback. No advertisement.
        let pair = try LoopPair(trace: Trace(), requestedPort: QUICLink.port)
        defer { pair.stop() }
        try require(pair.clock.snapshot != nil, "unverified explicit-port connection")
    }
    public static func run(count: Int = 120, metrics: Bool = false) throws {
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let spec = try VideoSpec()
        let tx = try Trace(retain: 4096, metrics: metrics ? SessionMetrics() : nil)
        let rx = try Trace(retain: 4096, metrics: metrics ? SessionMetrics() : nil)
        tx.metrics?.configure(spec, capture: .window)
        let source = try SyntheticFrameSource(spec, trace: tx)
        let host = try Publisher(
            source: source, spec: spec, lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: tx)
        let port = Locked<UInt16?>(nil)
        let ready = DispatchSemaphore(value: 0)
        host.onListening = { p in
            port.withLock { $0 = p }
            ready.signal()
        }
        host.start()
        defer { host.stop() }
        guard ready.wait(timeout: .now() + 4) == .success, let port = port.snapshot else {
            throw CheckError("listener")
        }
        let client = try Receiver(host: "127.0.0.1", port: port, identity: b, peer: a.pin, trace: rx)
        defer { client.stop() }
        let probes = Locked(0)
        client.onClock = { sample, at in
            if sample.rttNS >= 0 && sample.offsetNS.isFinite && at >= rx.origin {
                probes.withLock { $0 += 1 }
            }
        }
        let observed = Locked((n: 0, last: UInt64(0), bad: 0, peak: 0))
        let done = DispatchSemaphore(value: 0)
        client.onFrame = { [weak host] frame in
            let ids = try? Fidelity.readIDs(frame.pixel)
            let total = observed.withLock { state in
                if ids?.frame != frame.id || frame.id <= state.last { state.bad += 1 }
                state.n += 1
                state.last = frame.id
                state.peak = max(state.peak, host?.pending ?? 0)
                return state.n
            }
            if total == count { done.signal() }
        }
        client.onStop = { _ in done.signal() }
        client.start()
        try require(done.wait(timeout: .now() + Double(count) / 20 + 8) == .success, "app pipeline timeout")
        let stats = observed.snapshot
        try require(
            stats.n >= count && stats.bad == 0 && stats.peak <= 3 && host.session == client.session,
            "publisher receiver reconciliation \(stats)")
        try require(
            rx.total(.decoded) >= count && tx.total(.encoded) >= count && client.clock != nil
                && client.videoSpec == spec && probes.snapshot > 0,
            "pipeline trace and clock")
        if metrics {
            guard let owner = tx.metrics?.snapshot(for: .host), let viewer = rx.metrics?.snapshot(for: .viewer),
                let hostCounters = viewer.host, let clientCounters = owner.viewer
            else {
                throw CheckError("peer did not receive counters")
            }
            try require(
                hostCounters.hardware == true && hostCounters.capture == .window && hostCounters.encoded > 0
                    && clientCounters.hardware == true && clientCounters.decoded > 0 && clientCounters.presented == 0
                    && clientCounters.dropped > 0 && clientCounters.display == .unknown && owner.latency(.rtt) != nil
                    && viewer.latency(.rtt) != nil && viewer.sourceFPS != nil && viewer.latency(.source) == nil
                    && owner.latency(.encode) != nil && viewer.latency(.decode) != nil && !host.acceptsInput,
                "view-only snapshots, clock, hardware, mailbox drops or authorization")
        }
        print(
            "Publisher → Receiver \(stats.n) valid frames, peak unacknowledged \(stats.peak), superseded before encode \(host.dropped), before presentation \(client.mailbox.dropped)"
        )
        client.stop()
        host.stop()
        try require(!client.active && host.pending == 0 && client.mailbox.pop() == nil, "app teardown")
    }
}
#endif
