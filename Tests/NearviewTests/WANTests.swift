#if canImport(Testing)
import ClientCore
import Foundation
import InputCore
import HostCore
import MediaCore
import SharedProtocol
import Testing
import TransportCore
import Verification

extension VerificationTests {
    @Test func cellularJitterAndSustainedQueue() throws {
        var path = PathController(ceilingMbps: 20, overlay: true)
        var seed: UInt64 = 731
        for i in UInt64(0)..<300 {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let ms = 20 + Double((seed >> 32) % 51), now = i * 100_000_000
            path.sample(ms, at: now)
            #expect(path.targetKbps >= 7000 && path.allowsRefinement)
            var pacer = VideoPacer()
            let budget = try #require(path.budget)
            let permitted = pacer.charge(budget.refinementBytes, budget: budget, at: now + 180_000_000)
            #expect(permitted && budget.durationNS(bytes: budget.refinementBytes) <= 60_000_000)
        }
        #expect(path.targetKbps == 20_000)
        path.sample(220, at: 30_000_000_000)
        for i in 0..<10 {
            path.pressure(Feedback(rttMS: 220, ageMS: 0, loss: 0, thermal: 0),
                          at: 30_000_000_000 + UInt64(i) * 1_000_000)
        }
        #expect(path.targetKbps == 20_000)
        for i in UInt64(1)...8 {
            path.sample(220, at: 30_000_000_000 + i * 100_000_000)
            if i == 1 { #expect(path.targetKbps < 20_000 && !path.allowsRefinement) }
        }
        #expect(path.targetKbps <= 2500 && path.flightLimit == 1)
        for i in UInt64(1)...100 { path.sample(24, at: 31_000_000_000 + i * 100_000_000) }
        #expect(path.targetKbps >= 7000 && path.allowsRefinement)
    }

    @Test func cellularProbeWithOutstandingFrames() {
        // 60 Hz motion and in-flight ACKs exercise canSend as well as sample.
        let r = WANChecks.replay(.cellular)
        #expect(r.startKbps == 7000 && r.targetKbps.allSatisfy { $0 >= 7000 })
        #expect(r.targetKbps[9] >= 18_000 && r.targetKbps.last == 20_000)
        #expect(r.deliveredKbps.suffix(5).reduce(0, +) / 5 > 10_000)
        #expect(r.sent >= 1200 && r.maxInFlight <= 5 && r.bottleneckPeakUS < 10_000)
    }
    @Test func wanDirectCellular() {
        let result = WANChecks.replay(.direct)
        #expect(result == WANChecks.replay(.direct))
        #expect(result.startKbps == 7000 && result.sent >= 1200 && result.maxInFlight <= 5)
        #expect(result.queueP95US < 25_000 && result.bottleneckP95US < 18_000)
        #expect(result.targetKbps.suffix(5).allSatisfy { (5000...8500).contains($0) })
        #expect(result.deliveredKbps.suffix(5).reduce(0, +) / 5 > 4000)
    }
    @Test func wanBurstyRelay() {
        let result = WANChecks.replay(.congested)
        #expect(result.startKbps == 7000 && result.sent > 900 && result.freshnessDrops > 0)
        #expect(result.bottleneckPeakUS < 95_000 && result.bottleneckP95US < 25_000)
        #expect(result.queueP95US < 55_000 && result.maxInFlight <= 5)
        #expect(result.targetKbps[1] <= 3200 && result.targetKbps.suffix(5).allSatisfy { (1700...3800).contains($0) })
        #expect(result.deliveredKbps.suffix(5).reduce(0, +) / 5 > 1400)
    }
    @Test func wanCapacityChange() throws {
        let result = WANChecks.replay(.step)
        #expect(try #require(result.firstCutMS) <= 150)
        #expect(result.targetKbps[7] >= 6000 && result.targetKbps[8] <= 2500)
        #expect(result.targetKbps[15] < 3500 && result.targetKbps[21] > 5500)
        #expect(result.queueP95US < 25_000 && result.bottleneckPeakUS < 140_000)
        #expect(result.deliveredKbps[15] > 1700 && result.deliveredKbps[24] > 4000)
    }
    @Test func wanSensitivity() {
        for profile in WANChecks.Profile.allCases {
            for seed in [UInt64(1), 2, 3, 4, 5, 42, 251, 2026, 10301] {
                let r = WANChecks.replay(profile, seed: seed)
                #expect(r.sent + r.waiting + r.freshnessDrops == r.captures)
                #expect(r.maxInFlight <= 5 && r.sent >= 800)
                #expect(r.bottleneckP95US <= 30_000 && r.bottleneckPeakUS < 150_000)
                #expect(r.targetKbps.allSatisfy { (1200...20_000).contains($0) })
                if profile == .step {
                    #expect((r.firstCutMS ?? 1000) <= 200)
                    #expect((r.targetKbps.last ?? 0) >= 5000)
                }
            }
        }
    }
    @Test func wanPresetSelection() {
        let pick = Publisher.preferredPreset
        #expect(pick(.h264Realtime, true, false, .known) == .h264Realtime)
        #expect(pick(.h264Realtime, true, true, .known) == .hevcRealtime)
        #expect(pick(.h264Realtime, true, true, [.h264, .bt709]) == .h264Realtime)
        #expect(pick(.hevcRealtime, false, true, [.h264, .bt709]) == .h264Realtime)
        #expect(pick(.hevcLowLatency, false, true, .known) == .hevcRealtime)
        #expect(pick(.h264LowLatency, false, true, .known) == .h264Realtime)
        #expect(pick(.h264LowLatency, false, false, .known) == .h264LowLatency)
        let b = WANBudget(kbps: 14_000)
        #expect(b.admits(bytes: b.pictureBytes, outstanding: 0))
        #expect(!b.admits(bytes: b.pictureBytes, outstanding: 1))
        #expect(!b.admits(bytes: b.pictureBytes + 1, outstanding: 0))
        #expect(b.admits(bytes: 20_000, outstanding: 34_000))
    }

    @Test func wanLANParity() {
        for limit in VideoSpec.ladder {
            var old = BitrateController(ceiling: limit)
            var current = PathController(ceilingMbps: limit, overlay: false)
            for n in 0..<600 {
                let ms = Double(2 + n % 4)
                let t = UInt64(n) * 16_666_667
                let f = Feedback(rttMS: ms, ageMS: 1, loss: 0, thermal: 0)
                current.sample(ms, at: t)
                current.pressure(f, at: t)
                let rate = old.observe(f, at: t)
                #expect(current.budget == nil && current.flightLimit == 3)
                #expect(current.targetKbps == rate * 1000 && rate == limit)
            }
        }
    }
    @Test func wanEndpointAndDelay() {
        #expect(LAN.overlayDestination(sharedAddress(64, 0, 1)) && LAN.overlayDestination(sharedAddress(127, 255, 254)))
        #expect(LAN.overlayDestination("studio.test" + overlaySuffix) && !LAN.overlayDestination("host.lan"))
        #expect(!LAN.overlayDestination("192.168.10.2") && !LAN.overlayDestination(sharedAddress(128, 0, 1)))
        var policy = PathController(ceilingMbps: 15, overlay: false)
        policy.sample(4, at: 0)
        policy.sample(45, at: 10_000_000)
        #expect(policy.budget == nil)
        for n in 1...12 { policy.sample(44, at: UInt64(n) * 25_000_000) }
        #expect(policy.budget != nil && policy.targetKbps <= 7000)
        for n in 13...160 { policy.sample(3, at: UInt64(n) * 25_000_000) }
        #expect(policy.budget == nil && policy.targetKbps == 15_000)
        var rolling = PathEstimator(overlay: true)
        #expect(!rolling.record(.nan, at: 0) && !rolling.record(0, at: 0))
        let valid = rolling.record(2, at: 1_000_000_000)
        #expect(valid)
        let earlier = rolling.record(3, at: 0)
        #expect(!earlier)
        for n in 2...21 { _ = rolling.record(90, at: UInt64(n) * 1_000_000_000) }
        #expect(rolling.minimum == 90 && rolling.smoothed == 90 && rolling.statistics().highRTT)
        for n in 22...60 { rolling.record(3, at: UInt64(n) * 1_000_000_000) }
        #expect(rolling.link == .wan && !rolling.statistics().highRTT)
    }
    @Test func wanDelaySignal() {
        var abr = PathController(ceilingMbps: 15, overlay: true)
        abr.sample(40, at: 0)
        #expect(abr.targetKbps == 7000 && abr.allowsRefinement)
        abr.sample(130, at: 40_000_000)
        #expect(abr.rtt.queueDelay == 18 && abr.targetKbps == 7000 && abr.allowsRefinement)
        let blocked = Feedback(rttMS: 40, ageMS: 35, loss: 0, thermal: 0)
        for n in 1...20 { abr.pressure(blocked, at: UInt64(n) * 100_000_000) }
        #expect(abr.targetKbps == 1200)
        for n in 21...60 { abr.sample(40, at: UInt64(n) * 100_000_000, active: false) }
        #expect(abr.targetKbps == 1200)
        for n in 61...240 { abr.sample(40, at: UInt64(n) * 100_000_000) }
        #expect(abr.targetKbps == 15_000 && abr.allowsRefinement)
        let windowFull = abr.canSend(inFlightBytes: 120_000)
        #expect(!windowFull)
        let next = Feedback(rttMS: 40, ageMS: 16, loss: 0, thermal: 0)
        abr.pressure(next, at: 25_000_000_000)
        #expect(abr.targetKbps < 11_000)
    }
    @Test func wanRecoveryWindow() {
        let b = WANBudget(kbps: 1200)
        var p = VideoPacer()
        let idr = p.charge(9500, budget: b, at: 0, sync: true)
        let tooSoon = p.available(b, at: 70_000_000)
        let next = p.available(b, at: 100_000_000)
        let restored = p.charge(15_500, budget: b, at: 100_000_000)
        let clear = p.available(b, at: 205_000_000, recovery: true)
        #expect(idr && !tooSoon && next && restored && clear)
    }
    @Test func wanSharpTextThenMotion() {
        for rate in stride(from: 1200, through: 20_000, by: 25) {
            let b = WANBudget(kbps: rate)
            #expect(b.refinementBytes <= 96_000 && b.refinementBytes % 1200 == 0)
            #expect(b.quantum >= 1200 && b.durationNS(bytes: b.refinementBytes) <= (rate < 2400 ? 120_000_000 : 60_000_000))
            var pacer = VideoPacer()
            let oversize = pacer.charge(b.pictureBytes + 1, budget: b, at: 0)
            #expect(!oversize)
            let refined = pacer.charge(b.refinementBytes, budget: b, at: 0)
            #expect(refined)
            let resume = max(60_000_000, b.durationNS(bytes: b.refinementBytes))
            let ready = pacer.available(b, at: resume)
            #expect(ready)
            let motion = pacer.charge(rate * 1000 / 480, budget: b, at: resume)
            #expect(motion)
            let room = pacer.remaining(b, at: resume + 10_000_000)
            let overflow = pacer.charge(room + 1, budget: b, at: resume + 10_000_000)
            #expect(!overflow)
            #expect(pacer.remaining(b, at: resume + 105_000_000) == b.windowBytes)
        }
    }
    @Test func irohRouteDelayLossAndTelemetry() throws {
        func sample(_ route: TransportRoute, _ floor: Double, queue: Double = 0, loss: Double = 0) throws -> TransportSample {
            try #require(TransportSample(
                route: route, rttMS: floor + queue, minimumMS: floor, queueMS: queue, loss: loss))
        }
        #expect(TransportSample(route: .direct, rttMS: 4, minimumMS: 5, queueMS: 0, loss: 0) == nil)
        #expect(TransportSample(route: .relay, rttMS: .infinity, minimumMS: 2, queueMS: 1, loss: 0) == nil)
        var policy = PathController(ceilingMbps: 15, overlay: false)
        policy.sample(try sample(.direct, 112), at: 1)
        let startup = policy.targetKbps
        #expect(policy.budget != nil && policy.allowsRefinement)
        policy.sample(try sample(.direct, 112, queue: 26), at: 200_000_000)
        #expect(policy.targetKbps == startup && policy.allowsRefinement)
        policy.sample(try sample(.direct, 112, queue: 26), at: 300_000_000)
        let lowered = policy.targetKbps
        #expect(lowered < startup && !policy.allowsRefinement && policy.statistics.queueUS == 26_000)
        policy.sample(try sample(.direct, 112, queue: 30, loss: 0.1), at: 301_000_000)
        #expect(policy.targetKbps == lowered)
        policy.sample(try sample(.relay, 43), at: 400_000_000)
        #expect(policy.statistics.minimumUS == 43_000 && policy.statistics.queueUS == 0 && policy.targetKbps == startup)
        policy.sample(try sample(.relay, 43, loss: 0.09), at: 600_000_000)
        #expect(policy.targetKbps < lowered)
        policy.sample(try sample(.lan, 3), at: 800_000_000)
        #expect(policy.budget == nil && policy.targetKbps == 15_000 && policy.allowsRefinement)
        let environment = ReportEnvironment(
            version: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0),
            brand: "unlisted", screenRecording: false, accessibility: false, thermal: .nominal)
        for route in [TransportRoute.lan, .direct, .relay, .customRelay] {
            let metrics = SessionMetrics()
            let observed = try sample(route, 90, queue: 12)
            policy.sample(observed, at: 1_000_000_000)
            metrics.features.path.observe(observed)
            metrics.features.path.update(policy.rtt.statistics())
            metrics.features.path.receive(try PathStatistics(link: .wan, targetKbps: 2400, freshnessDrops: 7))
            metrics.features.path.drop()
            let report = SessionReport.markdown(metrics.snapshot(for: .viewer), environment: environment)
            for term in [route.rawValue, "RTT 102.0 ms", "Min 90.0 ms", "Queue 12.0 ms", "Target 2400 kb/s", "Dropped for freshness 8"] {
                #expect(report.contains(term))
            }
            for secret in ["Possible Relay", "https://", "nv3.", "nv4.", "nearview://", "unlisted"] {
                #expect(!report.contains(secret))
            }
        }
    }

    @Test func wanTelemetryWire() throws {
        let host = try PathStatistics(
            link: .wan, targetKbps: 4800, latestUS: 110000, minimumUS: 75000,
            smoothedUS: 95000, jitterUS: 13000, freshnessDrops: 17)
        #expect(host.wire.count == 24 && host.highRTT && host.queueUS == 20_000)
        #expect(try PathStatistics(wire: host.wire, from: .host) == host)
        #expect(throws: Fault.malformed) { try PathStatistics(wire: host.wire, from: .viewer) }
        #expect(throws: Fault.bounds) { try PathStatistics(link: .wan, targetKbps: 31_000) }
        #expect(throws: Fault.bounds) { try PathStatistics(link: .wan, latestUS: 10, minimumUS: 12, smoothedUS: 11) }
        #expect(throws: Fault.malformed) { try PathStatistics(wire: host.wire + Data([1]), from: .host) }
        var other = host.wire
        other[1] = 2
        #expect(throws: Fault.unsupported) { try PathStatistics(wire: other, from: .host) }
        let trace = try Trace(retain: 32, metrics: SessionMetrics())
        trace.features.path.update(try PathStatistics(link: .wan))
        trace.features.path.receive(host)
        trace.dropForFreshness(.viewer)
        trace.features.path.receive(host)
        trace.recordPath()
        let snapshot = try #require(trace.metrics?.snapshot(for: .viewer))
        let environment = ReportEnvironment(
            version: .init(majorVersion: 14, minorVersion: 0, patchVersion: 0),
            brand: "unlisted", screenRecording: false, accessibility: false, thermal: .nominal)
        let report = SessionReport.markdown(snapshot, environment: environment)
        for term in [
            "WAN / Overlay", "RTT 110.0 ms", "Target 4800 kb/s", "Dropped for freshness 18",
            "Queue 20.0 ms", "High RTT / Possible Relay",
        ] {
            #expect(report.contains(term))
        }
        #expect(!report.contains("unlisted"))
        #expect(trace.features.path.local?.freshnessDrops == 1)
        #expect(trace.metrics?.snapshot(for: .viewer).path?.freshnessDrops == 18)
        #expect(trace.samples.contains { $0.stage == .queueDelayUS && $0.count == 20_000 })
        #expect(trace.samples.contains { $0.stage == .highRTT && $0.count == 1 })
        #expect(trace.samples.allSatisfy { $0.event == nil && $0.frame == nil })
    }
    @Test func wanChannelSeparation() throws {
        var feedback = Framer(audioOnly: false, feedbackOnly: true)
        let join = try Packet(.feedbackJoin, session: 7, id: 1)
        #expect(try feedback.push(join.encoded) == [join])
        #expect(throws: Fault.malformed) { try Packet(.feedbackJoin, session: 7, id: 2) }
        let picture = try Packet(.picture, session: 7, id: 1, body: Data(repeating: 0, count: 14))
        #expect(throws: Fault.unauthorized) { try feedback.push(picture.encoded.prefix(Packet.header)) }
        var primary = Framer(audioOnly: false)
        #expect(throws: Fault.unauthorized) { try primary.push(join.encoded) }
        var audio = Framer(audioOnly: true)
        #expect(throws: Fault.unauthorized) { try audio.push(join.encoded) }
        let playback = AudioJitterBuffer()
        let block = try StereoBlock([Float](repeating: 0.1, count: 960), timestamp: 1)
        for _ in 0..<5 { playback.push(block) }
        #expect(playback.depthMS == 50)
        playback.constrainForWAN()
        var dropped = 0
        for _ in 0..<20 {
            dropped += playback.push(block)
            #expect(playback.depthMS <= 40)
        }
        #expect(dropped > 0)
    }
    @Test func wanPresentationFence() throws {
        let trace = try Trace()
        trace.features.path.update(try PathStatistics(link: .wan))
        let pixel = try SyntheticFrameSource(VideoSpec()).frame(id: 1).pixel
        let box = FrameMailbox()
        let seen = Locked([UInt64]())
        let pending = Locked<((Bool) -> Void)?>(nil)
        let ready = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: box, trace: trace) {
            return { frame, done in
                seen.withLock { $0.append(frame.id) }
                pending.withLock { $0 = done }
                ready.signal()
                return true
            }
        }
        defer { pump.stop() }
        pump.setVisible(true)
        box.submit(RawFrame(id: 1, pixel: pixel))
        try #require(ready.wait(timeout: .now() + 1) == .success)
        for id: UInt64 in 2...101 {
            if box.submit(RawFrame(id: id, pixel: pixel)) { trace.dropForFreshness(.viewer) }
        }
        #expect(ready.wait(timeout: .now() + 0.006) == .timedOut)
        #expect(box.pendingID == 101 && box.dropped == 99)
        #expect(trace.features.path.snapshot?.freshnessDrops == 99)
        pending.snapshot?(true)
        try #require(ready.wait(timeout: .now() + 1) == .success)
        #expect(seen.snapshot == [1, 101])
        // A missing drawable callback still allows the freshest candidate.
        box.submit(RawFrame(id: 102, pixel: pixel))
        try #require(ready.wait(timeout: .now() + 1) == .success)
        #expect(seen.snapshot == [1, 101, 102] && trace.total(.displayFallback) == 1)
        pending.snapshot?(true)
    }
    @Test func oversizedMotionCannotBorrowRecoveryCredit() throws {
        // Observed on a moving 2476 × 1600 desktop before any input or ACK delay.
        let budget = WANBudget(kbps: 7000)
        let spec = try VideoSpec(width: 2476, height: 1600, fps: 60, mbps: 20)
        let frame = try SyntheticFrameSource(spec).frame(id: 92)
        var tuning = EncoderTuning()
        tuning.wanBudget = budget
        let encoder = try VideoEncoder(spec, tuning: tuning)
        var pacer = VideoPacer()
        #expect(budget.pictureBytes == 104_400)
        for size in [budget.pictureBytes, budget.pictureBytes + 1, 105_896] {
            let unit = try AccessUnit(id: frame.id, sync: false, bytes: oversizeP(size - 5), hevc: false)
            let result = try BoundedVideo.fit(unit, frame: frame, encoder: encoder, budget: budget, refinement: false)
            let fits = size <= budget.pictureBytes
            #expect(unit.bytes.count == size)
            #expect((result?.bytes == unit.bytes) == fits)
            #expect(budget.admits(bytes: size, outstanding: 0) == fits)
            #expect((pacer.creditTime(bytes: size, budget: budget, at: 0) != nil) == fits)
        }
    }

    @Test func wanEncoderLimits() throws {
        for preset in [MediaPreset.h264Realtime, .hevcRealtime] {
            let spec = try VideoSpec(preset: preset)
            let source = try SyntheticFrameSource(spec)
            var tuning = EncoderTuning()
            tuning.limitNetworkBursts = true
            tuning.wanBudget = WANBudget(kbps: 4800)
            let encoder = try VideoEncoder(spec, tuning: tuning)
            var id: UInt64 = 1
            for rate in [4800, 1200, 2750, 7100, 14000] {
                let cap = WANBudget(kbps: rate)
                try encoder.setTarget(kbps: rate, wan: true)
                let frame = try source.frame(id: id)
                let initial = try encoder.encode(frame, forceIDR: true)
                let fitted = try BoundedVideo.fit(
                    initial, frame: frame, encoder: encoder, budget: cap, refinement: false)
                let first = try #require(fitted)
                id += 1
                #expect(first.bytes.count <= cap.pictureBytes)
                let decoder = try VideoDecoder(#require(encoder.config))
                _ = try decoder.decode(first)
                var largest = 0
                var delivered = 0
                var last = frame
                for _ in 0..<12 {
                    let compressed: AccessUnit
                    let next = try source.frame(id: id)
                    do { compressed = try encoder.encode(next) } catch EncodeDisposition.skipped {
                        id += 1
                        continue
                    }
                    largest = max(largest, compressed.bytes.count)
                    _ = try decoder.decode(compressed)
                    last = next
                    delivered += 1
                    id += 1
                }
                #expect(delivered > 0)
                let still = RawFrame(id: id, pixel: last.pixel)
                let sharp = try encoder.refine(still, activeRate: max(1, rate / 1000))
                let approved = try BoundedVideo.fit(
                    sharp, frame: still, encoder: encoder, budget: cap, refinement: true)
                #expect((approved == nil) == (sharp.bytes.count > cap.refinementBytes))
                if let approved { _ = try decoder.decode(approved) }
                let large = try AccessUnit(id: id, sync: false, bytes: oversizeP(cap.refinementBytes), hevc: false)
                let rejected = try BoundedVideo.fit(
                    large, frame: still, encoder: encoder, budget: cap, refinement: true)
                #expect(rejected == nil)
                id += 1
                let info = encoder.readback
                print(
                    "Burst", preset.rawValue, rate, info.windowBytes ?? 0, first.bytes.count, largest, sharp.bytes.count
                )
                #expect(info.hardware == true && decoder.hardware == true)
                #expect(info.realTime == true && info.reordering == false && first.sync)
                if let bytes = info.windowBytes { #expect(bytes == cap.windowBytes) }
            }
            try encoder.setTarget(kbps: 15_000, wan: false)
            if let bytes = encoder.readback.windowBytes { #expect(bytes == 375_000) }
        }
    }

    private func oversizeP(_ size: Int) -> Data {
        var b = Bytes()
        b.put(UInt32(size + 1))
        b.u8(0x41)
        b.append(Data(repeating: 0, count: size))
        return b.data
    }

    @Test func independentWANFeedback() throws {
        for preferHEVC in [false, true] { try checkWANSession(preferHEVC: preferHEVC) }
    }

    private func checkWANSession(preferHEVC: Bool) throws {
        final class Sink: InputInjector {
            let received = Locked([Injection]())
            func apply(_ event: Injection) -> Bool {
                received.withLock { $0.append(event) }
                return true
            }
        }
        let spec = try VideoSpec()
        let a = try DeviceIdentity.ephemeral()
        let b = try DeviceIdentity.ephemeral()
        let tx = try Trace(retain: 30_000, metrics: SessionMetrics())
        let rx = try Trace(retain: 30_000, metrics: SessionMetrics())
        let source = try SyntheticFrameSource(spec, trace: tx)
        let host = try Publisher(
            source: ToneSource(video: source), spec: spec, lan: .loopbackOnly, port: 0,
            identity: a, peer: b.pin, trace: tx, profile: .textPriority, preferHEVC: preferHEVC)
        let port = Locked<UInt16?>(nil)
        let ready = Locked(false)
        let stopped = Locked([Fault]())
        host.onStop = { why in stopped.withLock { $0.append(why) } }
        func wait(_ name: String, seconds: Double = 5, _ done: () -> Bool) throws {
            let deadline = Mono.ns + UInt64(seconds * 1e9)
            while !done() {
                guard Mono.ns < deadline, stopped.snapshot.isEmpty else {
                    throw CheckError(
                        "WAN \(name) \(stopped.snapshot) sent \(tx.total(.f5)) received \(rx.total(.decoded)) drops \(tx.total(.dropped)) sync \(tx.total(.recoveryRequested)) rate \(host.targetKbps) refinements \(tx.total(.refined))/\(tx.total(.refinementSkipped))"
                    )
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
        }
        host.onListening = { p in port.withLock { $0 = p } }
        host.onViewing = { _ in ready.withLock { $0 = true } }
        host.start()
        defer { host.stop() }
        try wait("bound") { port.snapshot != nil }
        let viewer = try Receiver(
            host: LAN.loopbackOnly.address, port: #require(port.snapshot), identity: b,
            peer: a.pin, trace: rx, offersInput: true, viaOverlay: true, deviceAudio: false)
        let injector = Sink()
        let authority = try InputAuthority(
            session: viewer.session, geometry: host.geometry.generation, injector: injector, trace: tx)
        let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] p in
            viewer?.send(p.kind, id: p.id, body: p.body) ?? false
        }
        viewer.onView = { remote.setGeometry($0.generation) }
        viewer.onControl = { try remote.receive($0) }
        viewer.onStop = { why in stopped.withLock { $0.append(why) } }
        host.onControl = { p in _ = authority.receive(p, now: Mono.ns, permitted: true) }
        let gate = DispatchSemaphore(value: 0)
        let holding = Locked(false)
        let pause = Locked(false)
        viewer.onFrame = { _ in
            if pause.withLock({ v in
                defer { v = false }
                return v
            }) {
                holding.withLock { $0 = true }
                _ = gate.wait(timeout: .now() + 0.8)
                holding.withLock { $0 = false }
            }
        }
        viewer.start()
        defer {
            gate.signal()
            viewer.stop()
        }
        try wait("warmup", seconds: 8) { ready.snapshot && rx.total(.decoded) >= 10 && rx.total(.audioDecode) >= 15 }
        #expect(host.negotiated.isSuperset(of: [.pathStatsV1, .viaOverlay, .feedbackStreamV1, .audioOpusV1]))
        #expect(host.spec.preset.hevc == preferHEVC && viewer.hardware == true)
        #expect(host.path.link == .wan && host.targetKbps <= 20_000)
        #expect(!remote.submit(.key(224, true)) && authority.held == 0)
        pause.withLock { $0 = true }
        try wait("video held") { holding.snapshot }
        let heard = rx.total(.audioDecode)
        let grant = try authority.enableLocally(now: Mono.ns, permitted: true)
        try host.send(grant.kind, id: grant.id, body: grant.body)
        try wait("grant", seconds: 0.5) { remote.interactive }
        #expect(remote.submit(.relative(64, 128)))
        #expect(DeveloperKeys().perform(DevMacro.defaults[0].action, physical: [], remote: remote))
        try wait("input and audio while video stopped", seconds: 0.5) {
            injector.received.snapshot.count == 5 && rx.total(.audioDecode) >= heard + 6
        }
        #expect(holding.snapshot)
        #expect(
            injector.received.snapshot == [
                .move(1, 2), .key(224, true), .key(6, true), .key(6, false), .key(224, false),
            ])
        #expect(authority.held == 0)
        #expect(remote.submit(.key(227, true)))
        try wait("held modifier") { authority.held == 1 }
        try #require(viewer.send(.release, id: 9))
        try wait("emergency release while video stopped") { authority.held == 0 }
        #expect(holding.snapshot && injector.received.snapshot.last == .key(227, false))
        try wait("backoff during stalled ACK", seconds: 0.6) {
            host.targetKbps == WANBudget.floorKbps && rx.total(.audioDecode) > heard + 12
        }
        #expect(holding.snapshot)
        #expect(host.pending <= 2)
        gate.signal()
        try wait("drain", seconds: 6) { rx.total(.decoded) >= 45 && rx.total(.targetKbps) > 0 }
        source.freeze(true)
        try wait("idle") { tx.features.local().idle }
        try wait("peer report") { rx.features.snapshot(for: .viewer).idle }
        let report = try #require(rx.features.path.snapshot)
        let cap = WANBudget(kbps: host.targetKbps)
        #expect(tx.samples.filter { $0.stage == .queue }.allSatisfy { ($0.count ?? 6) <= 2 })
        #expect(tx.total(.freshnessDrop) > 0 && rx.total(.freshnessDrop) > 0)
        let frames = tx.total(.f5)
        #expect(report.targetKbps > 0 && report.link == .wan && report.measured && report.freshnessDrops > 0)
        #expect(
            viewer.mailbox.dropped > 0 && viewer.mailbox.pendingID == tx.samples.last(where: { $0.stage == .f5 })?.frame
        )
        #expect(viewer.audio?.buffer.depthMS ?? 99 <= 40)
        #expect(tx.total(.refined) + tx.total(.refinementSkipped) == 1)
        if let id = tx.samples.last(where: { $0.stage == .refined })?.frame {
            let coded = try #require(tx.samples.last { $0.stage == .f4 && $0.frame == id }?.count)
            #expect(coded <= cap.refinementBytes)
        }
        #expect(tx.features.local().idleKbps == 0 && rx.total(.failure) == 0)
        if !preferHEVC {
            let probes = rx.total(.probe)
            try wait("quiet primary keepalive", seconds: 9) { rx.total(.probe) >= probes + 26 }
            #expect(tx.total(.f5) == frames)
        }
        try wait("drained") { host.pending == 0 && rx.total(.decoded) == frames }
        let captured = tx.total(.captured)
        let encoded = tx.total(.encoded)
        let accepted = tx.samples.filter { $0.stage == .encoded }.compactMap(\.frame)
        let submitted = Set(tx.samples.filter { $0.stage == .f5 }.compactMap(\.frame))
        #expect(Set(accepted).count == accepted.count && Set(accepted).isSubset(of: submitted))
        #expect(encoded <= captured)
        try #require(viewer.send(.refresh, id: Mono.ns))
        try wait("stationary recovery") { rx.total(.decoded) == frames + 1 && host.pending == 0 }
        #expect(tx.total(.captured) == captured && tx.total(.encoded) == encoded)
        var counters = Reader(try #require(tx.metrics?.localHost.wire))
        #expect(try HostCounters(reading: &counters).encoded == encoded)
        source.freeze(false)
        try wait("resume", seconds: 5) { rx.total(.decoded) >= frames + 9 }
        #expect(rx.total(.failure) == 0 && rx.total(.refresh) == 0)
        print(
            "WAN loopback", host.spec.preset.rawValue, "sent", tx.total(.f5), "rate", host.targetKbps,
            "refined", tx.total(.refined), "skipped", tx.total(.refinementSkipped), "recoveries",
            tx.total(.recoveryRequested))
    }
}
#endif
