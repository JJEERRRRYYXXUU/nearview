#if os(macOS)
import Darwin
import Foundation
import ClientCore
import MediaCore
import SharedProtocol
import HostCore
import TransportCore

public enum Endurance {
    static func rss() -> UInt64 {
        var basic = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &basic) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { ptr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), ptr, &count)
            }
        }
        return status == KERN_SUCCESS ? basic.resident_size : 0
    }
    private struct Totals {
        var last: UInt64 = 0, stamp: UInt64 = 0, peak = 0, rendered = 0, bad = 0, freezes = 0, maxGap = 0.0
    }
    private struct Checkpoint: Codable {
        let seconds: Double, source: Int, encoded: Int, decoded: Int, rendered: Int, errors: Int, peakPending: Int
        let mbps: Int, thermal: Int, rssBytes: UInt64, maxGapMS: Double, freezes: Int
    }
    public static func run(seconds: Int = 600) throws {
        guard (5...3600).contains(seconds) else { throw Fault.bounds }
        let spec = try VideoSpec()
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let tx = try Trace()
        let rx = try Trace()
        let source = try SyntheticFrameSource(spec, trace: tx)
        let renderer = try MetalRenderer()
        let target = try renderer.target(width: spec.width, height: spec.height)
        let host = try Publisher(
            source: source, spec: spec, lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: tx)
        let port = Locked<UInt16?>(nil)
        let ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        host.onListening = { p in
            port.withLock { $0 = p }
            ready.signal()
        }
        host.onStop = { _ in stopped.signal() }
        host.start()
        defer { host.stop() }
        guard ready.wait(timeout: .now() + 5) == .success, let port = port.snapshot else { throw Fault.transport }
        let client = try Receiver(
            host: "127.0.0.1", port: port, identity: b, peer: a.pin, trace: rx, frameEvent: Fidelity.verifiedEvent)
        defer { client.stop() }
        let stats = Locked(Totals())
        let first = DispatchSemaphore(value: 0)
        client.onStop = { _ in stopped.signal() }
        client.onFrame = { [weak host, weak client] output in
            autoreleasepool {
                guard let host, let client else { return }
                let pending = host.pending
                guard let newest = client.mailbox.pop(), newest.id == output.id,
                    (try? renderer.draw(newest, to: target, trace: rx, wait: true)) == true
                else {
                    stats.withLock { $0.bad += 1 }
                    return
                }
                let time = Mono.ns
                let n = stats.withLock { s in
                    if output.id <= s.last { s.bad += 1 }
                    if s.stamp > 0 {
                        let gap = Double(time - s.stamp) / 1e6
                        s.maxGap = max(s.maxGap, gap)
                        if gap >= 100 { s.freezes += 1 }
                    }
                    s.last = output.id
                    s.stamp = time
                    s.rendered += 1
                    s.peak = max(s.peak, pending)
                    return s.rendered
                }
                if n == 1 { first.signal() }
            }
        }
        client.start()
        guard first.wait(timeout: .now() + 5) == .success else { throw CheckError("startup") }
        let url = URL(fileURLWithPath: ".build/soak-\(seconds).json")
        let start = Mono.ns
        var history = [Checkpoint]()
        let json = JSONEncoder()
        json.outputFormatting = [.prettyPrinted, .sortedKeys]
        let sampleEvery = seconds >= 60 ? 30 : 1
        let times = Array(stride(from: sampleEvery, to: seconds, by: sampleEvery)) + [seconds]
        for second in times {
            let until = DispatchTime(uptimeNanoseconds: start + UInt64(second) * 1_000_000_000)
            guard stopped.wait(timeout: until) == .timedOut, client.active else {
                throw CheckError("premature disconnection")
            }
            let s = stats.snapshot
            let elapsed = Double(Mono.ns - start) / 1e9
            let checkpoint = Checkpoint(
                seconds: elapsed, source: tx.total(.source), encoded: tx.total(.encoded),
                decoded: rx.total(.decoded), rendered: s.rendered,
                errors: s.bad + rx.total(.failure) + tx.total(.failure),
                peakPending: s.peak, mbps: host.currentRate, thermal: ProcessInfo.processInfo.thermalState.rawValue,
                rssBytes: rss(), maxGapMS: s.maxGap, freezes: s.freezes)
            history.append(checkpoint)
            try json.encode(history).write(to: url, options: .atomic)
            print(
                String(
                    format: "%.1f s · %d rendered · %.3f fps · %.1f MiB resident · %d errors", elapsed, s.rendered,
                    Double(s.rendered - 1) / elapsed, Double(checkpoint.rssBytes) / 1_048_576, checkpoint.errors))
            fflush(stdout)
            try require(
                s.peak <= 3 && checkpoint.errors == 0 && s.rendered > 0 && Mono.ns - s.stamp < 2_000_000_000,
                "endurance bound or stale output")
        }
        try require(
            host.hardware == true && client.hardware == true && client.clock != nil,
            "hardware or clock became unavailable")
        client.stop()
        host.stop()
        host.waitForEncoder()
        try require(!client.active && host.pending == 0, "endurance teardown")
    }
}
#endif
