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

/// Feed the same 60 Hz timeline as the strict synthetic capture clock.
/// Coalesced sleeps can otherwise deliver a burst of input after a long
/// gap on a background test runner. Never block the main actor or skip a tick.
@MainActor private func parityTick(at target: UInt64) async throws {
    while Mono.ns < target {
        try Task.checkCancellation()
        let wake = DispatchSource.makeTimerSource(flags: .strict, queue: .global(qos: .userInteractive))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            wake.setEventHandler { done.resume() }
            wake.schedule(deadline: .init(uptimeNanoseconds: target), leeway: .microseconds(100))
            wake.activate()
        }
        wake.cancel()
    }
}

private final class ParityMouse: InputInjector {
    let position = Locked(0.0)
    let reads = Locked([UInt64]())
    let clamped = Locked(false), ranOnMain = Locked(false), absolute = Locked(false)
    let keys = Locked([Bool]())
    let scrolled = Locked(CGPoint.zero), zoomKeys = Locked([Bool]())
    func apply(_ event: Injection) -> Bool {
        if Thread.isMainThread { ranOnMain.withLock { $0 = true } }
        if case .move(let x, _) = event, !clamped.snapshot { position.withLock { $0 += x } }
        if case .absolute = event { absolute.withLock { $0 = true } }
        if case .key(225, let down) = event { keys.withLock { $0.append(down) } }
        if case .scroll(let x, let y) = event { scrolled.withLock { $0.x += x; $0.y += y } }
        if case .key(46, let down) = event { zoomKeys.withLock { $0.append(down) } }
        return true
    }
    func cursor(through: UInt32) -> CursorSample? {
        if Thread.isMainThread { ranOnMain.withLock { $0 = true } }
        reads.withLock { $0.append(Mono.ns) }
        return try? CursorSample(x: 0.5 + position.snapshot / 1238, y: 0.5, width: 1238, height: 800, through: through)
    }
}

/// Measure frames whose capture starts in each phase. All timestamps share the
/// local monotonic clock. Exclude startup, final refinement and undelivered frames.
private struct ParityWindow {
    let name: String
    let start, end: UInt64
    let minimumKbps, datagrams, cursorReads, cursorPackets: Int
    let widths: Set<Int>
    struct Results {
        let phase: String
        let encode, decode, latency, depth: Double
        let frames, syncs, flight: Int
    }
    func report(route: TransportRoute, tx: Trace, rx: Trace, syncIDs: Set<UInt64>,
                pictureBytes: [UInt64: Int]) throws -> Results {
        let host = tx.samples.sorted { $0.ns < $1.ns }
        let viewer = rx.samples
        func marks(_ stage: Stage, _ samples: [Sample], _ origin: UInt64) -> [UInt64: UInt64] {
            var times = [UInt64: UInt64]()
            for s in samples where s.stage == stage {
                if let f = s.frame { times[f] = origin + s.ns }
            }
            return times
        }
        let captures = marks(.f1, host, tx.origin)
        let encoded = marks(.f4, host, tx.origin)
        let work = marks(.f3, host, tx.origin)
        let arrivals = marks(.f8, viewer, rx.origin)
        let decoded = marks(.f9, viewer, rx.origin)
        let frames = captures.filter { (start..<end).contains($0.value) && decoded[$0.key] != nil }.keys
        try #require(frames.count >= 10)
        func median(_ from: [UInt64: UInt64], _ to: [UInt64: UInt64]) throws -> Double {
            let times = frames.compactMap { id -> Double? in
                guard let a = from[id], let b = to[id], b >= a else { return nil }
                return Double(b - a) / 1e6
            }.sorted()
            try #require(times.count == frames.count)
            return times[times.count / 2]
        }
        var active = 0, flight = 0
        var last = start, area: UInt64 = 0
        for sample in host {
            let at = tx.origin + sample.ns
            if at >= end { break }
            if sample.stage == .queue && at >= start { flight = max(flight, sample.count ?? 0) }
            guard sample.stage == .f5 || sample.stage == .f6 else { continue }
            let current = max(start, at)
            area += UInt64(active) * (current - last)
            last = current
            active += sample.stage == .f5 ? 1 : -1
            try #require((0...1).contains(active))
        }
        area += UInt64(active) * (end - last)
        let result = try Results(phase: name, encode: median(work, encoded), decode: median(arrivals, decoded),
                                 latency: median(captures, decoded), depth: Double(area) / Double(end - start),
                                 frames: frames.count, syncs: syncIDs.intersection(frames).count, flight: flight)
        // A retry can encode one source ID more than once. Count only the
        // received picture and cross-check it against the final attempt.
        var finalSizes = [UInt64: Int]()
        for sample in host where sample.stage == .f4 {
            if let id = sample.frame { finalSizes[id] = sample.count }
        }
        var bytes = 0
        for id in frames {
            let delivered = try #require(pictureBytes[id])
            try #require(delivered == finalSizes[id])
            bytes += delivered
        }
        let admission = try median(captures, work)
        let transfer = try median(encoded, arrivals)
        let payloadKbps = Int(Double(bytes) * 8_000_000 / Double(end - start))
        print("Parity", route == .direct ? "direct" : "relay", name, "width", widths.sorted(),
              "kbps", minimumKbps, "IDR", result.syncs, "flight", flight, "depth", result.depth,
              "frames", result.frames, "encode", result.encode, "decode", result.decode, "F1-F9", result.latency,
              "F1-F3", admission, "F4-F8", transfer,
              "payload", payloadKbps, "datagrams", datagrams, "reads", cursorReads, "cursor", cursorPackets)
        return result
    }
}

/// Use the same four crossovers in every environment. AB, BA, BA, AB
/// balances the position of each condition and cancels linear drift in
/// the paired differences. Each observation is a whole window median.
private enum ParityComparison {
    static let inputFirst = [false, true, true, false]

    static func median(_ differences: [Double]) throws -> Double {
        try #require(differences.count == inputFirst.count)
        try #require(differences.allSatisfy { $0.isFinite })
        let ordered = differences.sorted()
        return (ordered[1] + ordered[2]) / 2
    }
}

extension VerificationTests {
    @Test func pairedTimingKeepsSystematicRegressions() throws {
        #expect(ParityComparison.inputFirst == [false, true, true, false])
        for limit in [15.0, 5, 3] {
            // Linear drift in the background has opposite signs in BA and AB.
            let drift = ParityComparison.inputFirst.map { $0 ? -2.0 : 2.0 }
            #expect(try ParityComparison.median(drift) == 0)
            #expect(try ParityComparison.median(drift.map { $0 + limit }) == limit)
            let over = limit + 0.25
            #expect(try ParityComparison.median([over, -8, over, over]) > limit)
        }
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func interactiveVideoParity() async throws {
        try await compareVideo(route: .direct)
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func viewOnlyVideoControl() async throws {
        try await compareVideo(route: .relay)
    }

    @Test(.enabled(if: NativePeers.engine != nil)) @MainActor func delayedApplicationACKsDoNotCutVideoRate() async throws {
        try await compareVideo(route: .relay, delayACK: true)
    }

    // Match the same elapsed phase of the same scrolling desktop. Hardware
    // encode time can change late in *both* runs even with no input at all.
    // Admission, format, quality, recovery and lease checks apply in each run.
    @MainActor private func compareVideo(route: TransportRoute, delayACK: Bool = false) async throws {
        var trials = [(control: [ParityWindow.Results], active: [ParityWindow.Results])]()
        for (index, inputFirst) in ParityComparison.inputFirst.enumerated() {
            let pair = try await PairedSockets.make()
            print("Parity pair", index + 1, inputFirst ? "input first" : "control first")
            let first = try await runVideo(pair, route: route, approve: inputFirst, delayACK: delayACK)
            let second = try await runVideo(pair, route: route, approve: !inputFirst, delayACK: delayACK)
            try #require(first.count == 4 && second.count == 4)
            trials.append(inputFirst ? (second, first) : (first, second))
        }
        for (index, phase) in ["view", "idle", "moving", "trackpad"].enumerated() {
            var latency = [Double](), encode = [Double](), decode = [Double]()
            for trial in trials {
                let reference = trial.control[index], report = trial.active[index]
                try #require(reference.phase == "control-" + phase && report.phase == phase)
                latency.append(report.latency - reference.latency)
                encode.append(report.encode - reference.encode)
                decode.append(report.decode - reference.decode)
            }
            print("Parity observations", phase, "F1-F9", latency, "encode", encode, "decode", decode)
            let captureToDecode = try ParityComparison.median(latency)
            let encoding = try ParityComparison.median(encode)
            let decoding = try ParityComparison.median(decode)
            print("Parity delta", phase, "F1-F9", captureToDecode, "encode", encoding, "decode", decoding)
            #expect(captureToDecode < 15)
            #expect(encoding < 5)
            #expect(decoding < 3)
        }
    }

    @MainActor private func runVideo(_ pair: PairedSockets, route: TransportRoute,
                                     approve: Bool, delayACK: Bool) async throws -> [ParityWindow.Results] {
        // Keep the view-only reference and every input phase under the
        // same scheduling policy. End the activity even on a thrown check.
        let process = ProcessInfo.processInfo
        let measurement = process.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "Measure live 60 Hz capture, input and decode on a common clock")
        defer { process.endActivity(measurement) }
        let listener = try await CellularListener(pair.listen(), datagrams: true, route: route)
        let host = ArmedHost(direct: listener)
        defer { host.stop() }
        let tx = try Trace(retain: 32_000, metrics: SessionMetrics())
        let rx = try Trace(retain: 32_000, metrics: SessionMetrics())
        let spec = try VideoSpec(width: 2476, height: 1600, fps: 60, mbps: 20, preset: .hevcRealtime)
        let desktop = try MovingDesktop(spec, trace: tx)
        let initial = try desktop.backingSize.spec(like: spec, quality: nil)
        let control = Locked<HostControl?>(nil), sink = ParityMouse()
        host.start { arm in
            let pub = try Publisher(source: desktop, spec: initial, lan: nil, identity: nil,
                                    peer: pair.viewer.pin, trace: tx, sharing: arm)
            let bridge = HostControl(publisher: pub, display: 1, trace: tx,
                environment: .init(local: { true }, console: { true }, capture: { true }, permitted: { true },
                                   make: { _, _ in sink }))
            control.withLock { $0 = bridge }
            pub.onStop = { _ in bridge.shutdown(.disconnect) }
            return pub
        }
        try await until("parity listen") { host.port != nil }
        let channel = try await Cellular(pair.connect(), datagrams: true, route: route)
        let viewer = try Receiver(peer: pair.host.pin, trace: rx, direct: channel, offersInput: true,
                                  deviceAudio: false, preferredQuality: .sharpText)
        defer { viewer.stop() }
        let remote = RemoteController(session: viewer.session, trace: rx) { [weak viewer] p in
            viewer?.send(p.kind, id: p.id, body: p.body) ?? false
        }
        viewer.onControl = { try remote.receive($0) }
        viewer.onView = { remote.setGeometry($0.generation) }
        let widths = Locked(Set<Int>())
        let latest = Locked<RawFrame?>(nil)
        viewer.onFrame = { [weak viewer] frame in
            _ = viewer?.mailbox.pop()
            latest.withLock { $0 = frame }
            if let width = viewer?.videoSpec?.width { widths.withLock { $0.insert(width) } }
        }
        viewer.start()
        try await until("parity startup") {
            host.viewer?.waitingForPicture == false && viewer.clock != nil && rx.total(.decoded) >= 8
        }
        let publisher = try #require(host.viewer)
        let bridge = try #require(control.snapshot)
        // WAN timestamps advance per coded picture, not per desktop tick.
        // Observe one second of codec time before comparing input modes.
        // A cold encoder can exceed its peak hint even on an unloaded path.
        // Require an actual oversized attempt for any startup recovery and
        // forbid a second one, a rate cut or a format change.
        let budget = WANBudget(kbps: WANBudget.initialKbps)
        let firstConfig = channel.configs.snapshot
        try await until("parity codec startup") { rx.total(.decoded) >= spec.fps }
        let startup = tx.samples
        let recoveries = startup.indices.filter { startup[$0].stage == .recoveryRequested }
        #expect(recoveries.count <= 1)
        for index in recoveries {
            let previous = try #require(startup[..<index].last {
                $0.stage == .codedAttemptBytes || $0.stage == .f4 || $0.stage == .f3
            })
            let bytes = try #require(previous.count)
            #expect(previous.stage == .codedAttemptBytes && bytes > budget.pictureBytes)
            print("Startup prediction rejected", bytes, "limit", budget.pictureBytes)
        }
        #expect(startup.filter { $0.stage == .wanBudget }.allSatisfy { $0.count == budget.windowBytes })
        #expect(channel.pictureBytes.snapshot.values.allSatisfy { $0 <= budget.pictureBytes })
        #expect(widths.snapshot == [spec.width])
        let initialConfigs = channel.configs.snapshot
        let initialSyncs = channel.syncs.snapshot.count
        #expect(initialConfigs == firstConfig && initialConfigs == 1)
        #expect(initialSyncs == 1 + recoveries.count)
        let startingRate = publisher.targetKbps
        let ticks = 90
        var phases = [ParityWindow](), pictures = [RawFrame]()
        let pad = TrackpadContacts()
        func trackpadTick(_ tick: Int) throws {
            let lease = try #require(remote.lease)
            let platform = try #require(remote.trackpadPlatform)
            let time = Double(tick) / 60
            let start = tick == 1 || tick == 61
            let x = tick <= 60 ? Double(tick) : 0
            let y = tick <= 60 ? Double(tick * 5) : 0
            let r = tick <= 60 ? 40 : 40 + Double(tick - 60) / 2
            if start {
                _ = pad.begin([CGPoint(x: -40, y: 0), CGPoint(x: 40, y: 0)], time: time - 1.0 / 60,
                              preferences: .init(), platform: platform, reduceMotion: true)
            }
            var effects = pad.move([CGPoint(x: x - r, y: y), CGPoint(x: x + r, y: y)], time: time)
            if tick == 60 || tick == ticks { effects += pad.end(time: time) }
            for effect in effects {
                guard case .send(let payload, _) = effect else { throw Fault.malformed }
                try #require(remote.trackpad(payload, expected: lease))
            }
        }
        if delayACK {
            // Keep a full healthy 90-tick interval for rate and codec checks.
            // Then change just the ACK delay. Measure the View Only reference
            // under exactly the same feedback conditions as every input phase.
            let before = rx.total(.decoded)
            let start = Mono.ns
            var minimum = startingRate
            for n in 1...ticks {
                try await parityTick(at: start + UInt64(n) * 1_000_000_000 / 60)
                minimum = min(minimum, publisher.targetKbps)
            }
            #expect(rx.total(.decoded) >= before + 10)
            #expect(widths.snapshot == [spec.width])
            #expect(minimum == startingRate && listener.slowACK.count == 0)
            #expect(channel.syncs.snapshot.count == initialSyncs && channel.configs.snapshot == initialConfigs)
            listener.slowACK.start()
        }
        // Repeat the same moving source timeline in the View Only control.
        // Exercise the actual recognizer, fenced stream and host input queue.
        for name in ["view", "idle", "moving", "trackpad"] {
            let moves = channel.offered.snapshot, reads = sink.reads.snapshot.count
            let feedback = channel.cursorPackets.snapshot
            widths.withLock { $0.removeAll() }
            var minimum = publisher.targetKbps
            let start = Mono.ns
            let priorACKs = listener.slowACK.count
            if approve && name == "idle" { try bridge.enableFromLocalAction() }
            for n in 1...ticks {
                let next = start + UInt64(n) * 1_000_000_000 / 60
                try await parityTick(at: next)
                if approve && name == "moving" { remote.delta(x: 1, y: 0) }
                if approve && name == "trackpad" { try trackpadTick(n) }
                minimum = min(minimum, publisher.targetKbps)
            }
            let delayed = listener.slowACK.count - priorACKs
            #expect(delayACK ? delayed > 0 : delayed == 0)
            if delayACK { print("Delayed video ACKs", name, delayed) }
            #expect(remote.interactive == (approve && name != "view"))
            pictures.append(try #require(latest.snapshot))
            phases.append(ParityWindow(name: approve ? name : "control-" + name, start: start, end: Mono.ns, minimumKbps: minimum,
                                       datagrams: channel.offered.snapshot - moves,
                                       cursorReads: sink.reads.snapshot.count - reads,
                                       cursorPackets: channel.cursorPackets.snapshot - feedback, widths: widths.snapshot))
        }
        desktop.source.freeze(true)
        if approve {
            try await until("parity final move and trackpad") {
                sink.position.snapshot == Double(ticks) && sink.scrolled.snapshot == CGPoint(x: 60, y: 300)
                    && sink.zoomKeys.snapshot == [true, false, true, false]
            }
        } else {
            #expect(sink.scrolled.snapshot == .zero && sink.zoomKeys.snapshot.isEmpty)
        }
        try await until("parity drain") { publisher.pending == 0 && tx.total(.videoIdle) > 0 }
        let syncs = channel.syncs.snapshot, sizes = channel.pictureBytes.snapshot
        let ids = Set(syncs)
        try #require(ids.count == syncs.count)
        let reports = try phases.map {
            try $0.report(route: route, tx: tx, rx: rx, syncIDs: ids, pictureBytes: sizes)
        }
        print("Parity tail", route == .direct ? "direct" : "relay", "config", channel.configs.snapshot - initialConfigs,
              "IDR", ids.count - initialSyncs, "target", publisher.targetKbps,
              "recoveries", tx.total(.recoveryRequested), "encoder skips", tx.total(.encoderSkipped))
        // Timing is compared with the matching control after both complete.
        #expect(startingRate == 7000)
        #expect(channel.configs.snapshot == initialConfigs)
        #expect(ids.count == initialSyncs)
        #expect(tx.total(.recoveryRequested) == recoveries.count)
        let expectedCounts = [0, 0, approve ? ticks : 0, 0]
        #expect(phases.map(\.datagrams) == expectedCounts)
        #expect(phases[1].cursorReads == 0 && phases[1].cursorPackets == 0)
        if approve { #expect((1...30).contains(phases[2].cursorReads)) }
        else { #expect(phases[2].cursorReads == 0) }
        #expect(phases[2].cursorPackets <= phases[2].cursorReads)
        for (phase, report) in zip(phases, reports) {
            #expect(phase.widths == [spec.width])
            #expect(phase.minimumKbps == startingRate)
            #expect(report.flight <= 2 && report.depth <= 1)
            #expect(report.syncs == 0)
        }
        // Measure one retained decoder output per window against its own
        // exact synthetic source, off the timed streaming path. No image files.
        let reference = try SyntheticFrameSource(spec)
        var scores = [Fidelity]()
        for (phase, picture) in zip(phases, pictures) {
            let frame = try reference.frame(id: picture.id)
            let score = try Fidelity(source: frame.pixel, decoded: picture.pixel)
            scores.append(score)
            print("Fidelity", route == .direct ? "direct" : "relay", phase.name, "SSIM", score.ssim,
                  "edge", score.edgeMAE, "PSNR", score.psnrDB)
        }
        #expect(scores.allSatisfy { $0.ssim >= scores[0].ssim - 0.04 })
        guard approve else {
            #expect(!bridge.interactive && !remote.interactive && sink.reads.snapshot.isEmpty)
            return reports
        }

        // A stationary display must stay idle during relative input. On the
        // relay trial accept datagrams locally but discard all of them.
        let settled = rx.total(.decoded)
        let beforeLoss = channel.offered.snapshot
        let more = route == .relay ? 135 : 15
        channel.blackhole.withLock { $0 = route == .relay }
        let start = Mono.ns
        for n in 1...more {
            let target = start + UInt64(n) * 1_000_000_000 / 60
            try await parityTick(at: target)
            remote.delta(x: 1, y: 0)
        }
        #expect(remote.sequence([.key(225, true), .key(225, false)]))
        try await until("stationary tail and key up") {
            sink.position.snapshot == Double(ticks + more) && sink.keys.snapshot == [true, false]
        }
        if route == .relay {
            #expect(!rx.features.pipeline.datagrams)
            #expect((1..<more).contains(channel.offered.snapshot - beforeLoss))
        } else {
            #expect(rx.features.pipeline.datagrams)
        }
        try await Task.sleep(for: .milliseconds(175))
        #expect(rx.total(.decoded) == settled && publisher.pending == 0)
        #expect(channel.configs.snapshot == initialConfigs && channel.syncs.snapshot.count == initialSyncs)

        // A new sequence at the same clamped position must not echo.
        let messages = channel.cursorPackets.snapshot
        let reads = sink.reads.snapshot.count
        sink.clamped.withLock { $0 = true }
        remote.delta(x: 1, y: 0)
        try await until("clamped cursor read") { sink.reads.snapshot.count > reads }
        try await Task.sleep(for: .milliseconds(110))
        #expect(channel.cursorPackets.snapshot == messages)
        let after = sink.reads.snapshot
        #expect(zip(after, after.dropFirst()).allSatisfy { $1 - $0 >= 50_000_000 })
        let target = try ContentPoint(x: 0.3, y: 0.4, generation: publisher.geometry.generation)
        #expect(remote.submit(.absolute(target)))
        try await until("absolute point") { sink.absolute.snapshot }
        #expect(remote.setInputEnabled(false))
        try await until("paused") { bridge.hostInteractiveAuthorized && !bridge.interactive }
        try await Task.sleep(for: .milliseconds(150))
        #expect(sink.reads.snapshot == after && channel.cursorPackets.snapshot == messages)
        #expect(!sink.ranOnMain.snapshot)
        #expect(remote.setInputEnabled(true))
        try await until("resumed") { bridge.interactive }
        #expect(bridge.interactive && remote.interactive)
        bridge.revoke(.local)
        try await until("parity revoked") { !remote.hostInteractiveAuthorized }
        return reports
    }
}
#endif
