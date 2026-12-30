#if os(macOS)
import ClientCore
import CoreVideo
import Foundation
import InputCore
import MediaCore
import Metal
import QuartzCore
import SharedProtocol

public enum SessionChecks {
    public static func persistence() throws {
        let suite = "NearviewTests." + UUID().uuidString
        guard let store = UserDefaults(suiteName: suite) else { throw Fault.missing }
        defer { store.removePersistentDomain(forName: suite) }
        let setting = DisplaySyncPreference(defaults: store)
        try require(!setting.enabled && !PresentationSettings.standard.synchronized, "expected Off on first launch")
        setting.enabled = true
        guard let reopened = UserDefaults(suiteName: suite) else { throw Fault.missing }
        let next = DisplaySyncPreference(defaults: reopened)
        try require(next.enabled, "VSync On did not survive a new model")
        next.enabled = false
        try require(!DisplaySyncPreference(defaults: store).enabled, "VSync Off did not persist")
    }

    @MainActor public static func liveLayer() async throws {
        let metrics = SessionMetrics()
        let trace = try Trace(metrics: metrics)
        let inbox = FrameMailbox()
        let layer = CAMetalLayer()
        layer.device = MTLCreateSystemDefaultDevice()
        layer.displaySyncEnabled = false
        layer.maximumDrawableCount = 2
        let gate = DispatchSemaphore(value: 0)
        let waiting = Locked(false)
        let timedOut = Locked(false)
        let pump = PresentationPump(inbox: inbox, trace: trace) {
            waiting.withLock { $0 = !Thread.isMainThread }
            if gate.wait(timeout: .now() + 2) != .success { timedOut.withLock { $0 = true } }
            return { _, complete in
                complete(true)
                return true
            }
        }
        defer {
            gate.signal()
            pump.stop()
        }
        var pixel: CVPixelBuffer?
        guard
            CVPixelBufferCreate(
                nil, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil, &pixel) == kCVReturnSuccess, let pixel
        else { throw Fault.hardware }
        pump.setVisible(true)
        inbox.submit(RawFrame(id: 1, pixel: pixel))
        for _ in 0..<200 where !waiting.snapshot { try await Task.sleep(for: .milliseconds(5)) }
        try require(waiting.snapshot && Thread.isMainThread, "missing background drawable stall")
        // The main actor alone releases the stalled drawable. A synchronous
        // queue hop would time out. Coalescing must keep only the last state.
        let start = Mono.ns
        for i in 0...1000 { pump.setDisplaySync(i.isMultiple(of: 2), on: layer) }
        let elapsed = Mono.ns - start
        try require(
            elapsed < 100_000_000 && !timedOut.snapshot && !layer.displaySyncEnabled
                && metrics.localViewer.display == .unknown, "sync toggle waited on the presentation queue")
        gate.signal()
        for _ in 0..<200 where metrics.localViewer.display != .on { try await Task.sleep(for: .milliseconds(5)) }
        try require(layer.displaySyncEnabled && metrics.localViewer.display == .on, "live On readback")
        pump.setVisible(false)
        pump.setDisplaySync(false, on: layer)
        for _ in 0..<200 where metrics.localViewer.display != .off { try await Task.sleep(for: .milliseconds(5)) }
        try require(
            !layer.displaySyncEnabled && layer.maximumDrawableCount == 2 && !layer.presentsWithTransaction,
            "Off must apply without a new frame or drawable reconfiguration")
        pump.stop()
        pump.setDisplaySync(true, on: layer)
        try await Task.sleep(for: .milliseconds(20))
        try require(!layer.displaySyncEnabled && !timedOut.snapshot, "stopped layer mutated or queue stalled")
        print("Main actor enqueued 1,001 sync changes during a blocked acquisition in \(Double(elapsed)/1e6) ms")
    }

    private static var environment: ReportEnvironment {
        ReportEnvironment(
            version: OperatingSystemVersion(majorVersion: 15, minorVersion: 2, patchVersion: 1),
            brand: "Apple M4 Pro", screenRecording: true, accessibility: false, thermal: .fair)
    }

    public static func metrics() throws {
        let m = SessionMetrics()
        let trace = try Trace(metrics: m)
        m.configure(try VideoSpec(preset: .hevcRealtime))
        m.setDecoder(true)
        m.setDisplay(.off)
        m.begin(at: 1_000_000_000)
        let host = SessionMetrics()
        host.configure(try VideoSpec(preset: .hevcRealtime), capture: .window)
        let t = try Trace(metrics: host)
        let clock = try ClockSample(100_000_000, 106_000_000, 107_000_000, 103_000_000)
        m.receive(host.localHost, at: 1_000_000_000, clock: clock, now: 1_000_000_000)
        for id: UInt64 in 1...360 {
            let base = 1_000_000_000 + id * 20_000_000
            t.mark(.captured, id)
            if id.isMultiple(of: 30) {
                m.receive(host.localHost, at: base, clock: clock, now: base)
            }
            trace.mark(.f7, id, at: base)
            m.source(frame: id, hostNS: base + 3_000_000, clock: clock, received: base)
            trace.mark(.f8, id, at: base + 1_000_000)
            trace.mark(.f9, id, at: base + 2_000_000)
            trace.mark(.decoded, id)
            trace.mark(.f10, id, at: base + 2_500_000)
            trace.mark(.f10, id, at: base + 3_000_000)
            let shown = base + 3_000_000 + id * 1000
            trace.mark(.f11, id, at: shown)
            trace.mark(.f11, id, at: shown + 1)
        }
        let snapshot = m.snapshot(for: .viewer, at: 8_210_000_000)
        let q = snapshot.latency(.present)
        try require(
            q?.count == 300 && q?.median == 0.210 && q?.p95 == 0.345 && q?.p99 == 0.357,
            "wrong rolling nearest ranks or retry attribution")
        try require(
            snapshot.latency(.source)?.median == 5.210 && snapshot.latency(.local)?.median == 3.210,
            "source clock offset or receive time")
        try require(
            snapshot.latency(.rtt)?.median == 2 && snapshot.viewer?.presented == 360 && snapshot.metalFPS == 50
                && snapshot.sourceFPS == 50 && snapshot.seconds == 7, "live HUD accounting")
        let idle = m.snapshot(for: .viewer, at: 11_000_000_000)
        try require(idle.sourceFPS == nil && idle.metalFPS == 0, "stale probe or presentation rate")
        let av = SessionMetrics()
        av.transportRTT(milliseconds: .infinity)
        av.transportRTT(milliseconds: -1)
        av.transportRTT(milliseconds: 1.5)
        try require(av.snapshot(for: .host).latency(.rtt)?.median == 1.5, "legacy RTT sample")
        av.setDisplay(.sampleBuffer)
        let avTrace = try Trace(metrics: av)
        avTrace.mark(.f10, 1)
        let fallback = av.snapshot(for: .viewer)
        try require(
            fallback.metalFPS == nil && fallback.latency(.present) == nil && fallback.viewer?.display == .sampleBuffer,
            "submission counted as a presentation")
    }

    public static func modeChange() throws {
        let m = SessionMetrics()
        let trace = try Trace(metrics: m)
        m.setDisplay(.off)
        for id: UInt64 in 1...2 {
            trace.mark(.f7, id, at: 1)
            trace.mark(.f8, id, at: 2)
            trace.mark(.f9, id, at: 3)
            trace.mark(.decoded, id)
            trace.mark(.f10, id, at: 4)
        }
        trace.mark(.f11, 1, at: 2_000_004)
        let off = m.snapshot(for: .viewer)
        m.setDisplay(.on)
        trace.mark(.f11, 2, at: 25_000_004)
        let switched = m.snapshot(for: .viewer)
        try require(
            off.latency(.present)?.median == 2 && switched.latency(.present) == nil && switched.latency(.local) == nil
                && switched.latency(.decode)?.count == 2 && switched.viewer?.presented == 2
                && switched.viewer?.display == .on,
            "old in-flight latency crossed VSync change, or session counters reset")
        trace.mark(.f7, 3, at: 1)
        trace.mark(.f9, 3, at: 3)
        trace.mark(.decoded, 3)
        trace.mark(.f10, 3, at: 4)
        trace.mark(.f11, 3, at: 21_000_004)
        m.setDisplay(.on)
        try require(
            m.snapshot(for: .viewer).latency(.present)?.median == 21 && m.localViewer.presented == 3,
            "new-mode samples missing")
    }

    public static func reportFormatting() throws {
        let m = SessionMetrics()
        let trace = try Trace(metrics: m)
        m.begin(at: 1_000_000_000)
        m.configure(try VideoSpec(), capture: .display)
        m.setEncoder(true)
        trace.mark(.captured, 101)
        trace.mark(.f2, 101, at: 1_000_000_000)
        trace.mark(.f3, 101, at: 1_001_000_000)
        trace.mark(.f4, 101, at: 1_003_000_000)
        trace.mark(.encoded, 101)
        let viewer = SessionMetrics()
        viewer.setDisplay(.on)
        viewer.setDecoder(true)
        let clock = try ClockSample(0, 1_000_000, 2_000_000, 3_000_000)
        viewer.receive(m.localHost, at: 2_000_000, clock: clock)
        m.receive(viewer.localViewer)
        m.issue(.fault(.timeout))
        let report = SessionReport.markdown(m.snapshot(for: .host, at: 44_000_000_000), environment: environment)
        for token in [
            "## Nearview session report · Host", "macOS 15.2.1 · Apple M4 Pro · Thermal fair · 43 s",
            "Screen Recording true · Accessibility false", "ScreenCaptureKit display", "H.264 RealTime · 1920 × 1080",
            "HW encode true · HW decode true · VSync On", "Captured 1 · Encoded 1 · Decoded 0 · Unique presented 0",
            "Dropped (host / viewer) 0 / 0", "Held-input cleanup attempts 0", "Recent codes timeout",
            "| RTT | 1 | 2.00 | 2.00 | 2.00 |", "| Encode F3–F4 | 1 | 2.00 | 2.00 | 2.00 |",
        ] { try require(report.contains(token), "report field missing: \(token)") }
        let missing = SessionReport.markdown(SessionMetrics().snapshot(for: .host), environment: environment)
        try require(
            missing.contains("VSync —") && missing.contains("Unique presented —")
                && missing.contains("| RTT | 0 | — | — | — |"), "missing peer data reported as measured")
    }
}
#endif

#if os(macOS)
extension SessionChecks {
    public static func reportPrivacy() throws {
        let trace = try Trace.session(record: false, role: "host")
        guard let metrics = trace.metrics else { throw Fault.missing }
        let mock = MockInputInjector()
        let authority = try InputAuthority(session: 81_234_567_891, geometry: 6_456_789, injector: mock, trace: trace)
        let remote = RemoteController(session: authority.session, trace: trace) { p in
            authority.receive(p, now: Mono.ns, permitted: true)
        }
        remote.setGeometry(authority.geometry)
        try remote.receive(authority.enableLocally(now: Mono.ns, permitted: true))
        let secret = "PRIVATE_秘密_9137" + "@invalid.example"
        try require(
            remote.submit(.text(secret)) && remote.submit(.key(82, true)) && remote.submit(.button(.primary, true)),
            "canary delivery to mock")
        authority.revoke(.locked, terminal: true)
        try require(authority.held == 0 && mock.events.contains(.text(secret)), "mock cleanup")
        trace.mark(.queue, 145_268_943, event: 92_384_756, count: 8_143_574)
        let env = ReportEnvironment(
            version: OperatingSystemVersion(majorVersion: 15, minorVersion: 0, patchVersion: 0),
            brand: "Apple M4 Pro\n\(secret)\nWindow title: Confidential · 192.0.2.7", screenRecording: false,
            accessibility: true, thermal: .serious)
        let now = Mono.ns
        let pipeline = metrics.features.pipeline
        pipeline.lane(true)
        pipeline.queue(1)
        pipeline.frame(since: now - 7_000_000, at: now)
        pipeline.receive(PipelineSample(datagrams: true, queue: 0, codecUS: 2300, stale: 3,
                                        fps: 60, kbps: 7120, pointerHz: 59))
        let report = SessionReport.markdown(metrics.snapshot(for: .host, at: now), environment: env)
        for forbidden in [
            secret, "PRIVATE", "秘密", "invalid.example", "window title", "Confidential", "192.0.2", "Apple M4",
            "81234567891", "6456789", "145268943", "92384756", "8143574", "82", "key", "primary", "png",
            "pixel", "data:", "clipboard", "address", "fingerprint", "file:", "/Users" + "/", "identifier",
        ] {
            try require(!report.lowercased().contains(forbidden.lowercased()), "sensitive report field")
        }
        let expected = """
            ## Nearview session report · Host

            - macOS 15.0.0 · Unknown · Thermal serious · 0 s
            - Local permissions — Screen Recording false · Accessibility true
            - Capture — · Stream —
            - HW encode — · HW decode — · VSync —
            - Captured 0 · Encoded 0 · Decoded — · Unique presented —
            - Dropped (host / viewer) 0 / — · Held-input cleanup attempts 2
            - Recent codes locked
            - Encode 7.0 ms · Decode 2.3 ms
            - Send queue 1 frame · Stale 3
            - 1 fps · 7.12 Mbps · Datagram 59 Hz

            | Latency (ms) | Samples | Median | p95 | p99 |
            |---|---:|---:|---:|---:|
            | RTT | 0 | — | — | — |

            Latest 300 valid samples per local stage. Presentation timings reset on VSync change. Peer counts reflect the last exchange. — means unavailable.

            """
        try require(report == expected && trace.samples.isEmpty, "unexpected report content or retained event")
    }

    public static func fileSafety() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bundle = root.appendingPathComponent(".build/apps/NearviewMac.app")
        guard let folder = SessionReport.directory(for: bundle) else { throw Fault.validation }
        try require(
            folder.path == root.appendingPathComponent(".build/reports").path
                && SessionReport.directory(for: root.appendingPathComponent("apps/NearviewHost.app")) == nil,
            "report escaped checkout")
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = SessionMetrics().snapshot(for: .viewer)
        let a = try SessionReport.save(snapshot, environment: environment, directory: folder, at: stamp)
        let b = try SessionReport.save(snapshot, environment: environment, directory: folder, at: stamp)
        let mode = try fm.attributesOfItem(atPath: a.path)[.posixPermissions] as? NSNumber
        let contents = try String(contentsOf: a, encoding: .utf8)
        try require(
            a != b && mode?.intValue == 0o600 && a.lastPathComponent == "nearview-session-20231114-221320-000Z.md"
                && contents == SessionReport.markdown(snapshot, environment: environment),
            "file collision, permissions or unexpected contents")
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        try mustReject("followed a redirected reports folder") {
            _ = try SessionReport.save(snapshot, environment: environment, directory: link)
        }
    }

    @MainActor public static func exportRecovery() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("reports")
        try Data().write(to: folder)
        let reports = SessionReports(.viewer, directory: folder, environment: { environment })
        let m = SessionMetrics()
        m.begin()
        m.setDisplay(.off)
        reports.begin(m)
        reports.finish(.fault(.timeout))
        m.setDisplay(.on)
        try require(reports.snapshot().viewer?.display == .off, "ended session changed after cutoff")
        reports.export()
        for _ in 0..<100 where reports.phase == .writing { try await Task.sleep(for: .milliseconds(10)) }
        try require(reports.phase == .failed, "file conflict not surfaced")
        try fm.removeItem(at: folder)
        reports.export()
        reports.export()
        for _ in 0..<100 where reports.phase == .writing { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        try require(reports.phase == .saved && saved.count == 1, "retry or duplicate export")
        let text = try String(contentsOf: saved[0], encoding: .utf8)
        try require(text.contains("Recent codes timeout") && text.contains("VSync Off"), "post-stop report lost")
        reports.begin(SessionMetrics())
        try require(reports.snapshot().issues.isEmpty, "stale report reached next session")
    }

    public static func counterProtocol() throws {
        let capabilities = try Capabilities(wire: Capabilities.viewer.union(.metrics).wire)
        try require(
            capabilities.contains(.metrics) && !capabilities.contains(.interaction)
                && !Capabilities.phone.contains(.metrics), "metrics permission or phone capability changed")
        let future = try Capabilities(wire: Data([0x80, 0x0F]))
        try require(future == [.viewer, .multiDisplay] && !future.contains(.interaction), "display capability granted authority")
        let m = SessionMetrics()
        m.setDisplay(.on)
        m.setDecoder(true)
        let host = m.localHost
        let viewer = m.localViewer
        let request = try Packet(.metricsProbe, session: 2, id: 4, body: words(4) + viewer.wire)
        let reply = try Packet(.metricsEcho, session: 2, id: 4, body: words(4, 5, 6) + host.wire)
        var parser = Framer()
        var packets = [Packet]()
        for byte in request.encoded + reply.encoded { packets += try parser.push(Data([byte])) }
        try parser.finish()
        try require(
            packets == [request, reply] && request.kind.fromClient && !request.kind.fromHost && reply.kind.fromHost
                && !reply.kind.fromClient, "telemetry direction or incremental framing")
        var v = Reader(viewer.wire)
        var h = Reader(host.wire)
        let decodedV = try ViewerCounters(reading: &v)
        let decodedH = try HostCounters(reading: &h)
        try require(
            decodedV == viewer && decodedH == host && viewer.wire.count == 18 && host.wire.count == 18,
            "fixed counter round trip")
        for index in [7, 16, 17] {
            var bad = viewer.wire
            bad[index] = 255
            try mustReject("invalid viewer counters") {
                var reader = Reader(bad)
                _ = try ViewerCounters(reading: &reader)
            }
            var other = host.wire
            other[index] = 255
            try mustReject("invalid host counters") {
                var reader = Reader(other)
                _ = try HostCounters(reading: &reader)
            }
        }
        try mustReject("out of range peer RTT") {
            var bad = viewer.wire
            bad[15] = 0
            var reader = Reader(bad)
            _ = try ViewerCounters(reading: &reader)
        }
        try mustReject("counter correlation") { _ = try Packet(.metricsProbe, session: 2, id: 3, body: request.body) }
        try mustReject("counter trailer") {
            _ = try Packet(.metricsEcho, session: 2, id: 4, body: reply.body + Data([0]))
        }
        let unit = try AccessUnit(id: 9, sync: true, bytes: Data([0, 0, 0, 1, 0x65]), hevc: false)
        let p = try Packet(.timedPicture, session: 3, id: 9, body: unit.payload(sequence: 2, sourceNS: 123))
        let (seq, decoded, stamp) = try AccessUnit.unpackVideo(p, hevc: false)
        try require(seq == 2 && stamp == 123 && decoded.bytes == unit.bytes && decoded.id == 9, "source stamp")
        try mustReject("legacy picture reader accepted timed media") { _ = try AccessUnit.unpack(p, hevc: false) }
        try mustReject("zero source time") {
            let empty = try Packet(.timedPicture, session: 3, id: 9, body: unit.payload(sequence: 2, sourceNS: 0))
            _ = try AccessUnit.unpackVideo(empty, hevc: false)
        }
    }
}
#endif
