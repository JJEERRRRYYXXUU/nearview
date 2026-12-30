#if canImport(Testing)
@testable import ClientCore
import Foundation
@testable import HostCore
import InputCore
import MediaCore
import Verification
import SharedProtocol
import Testing
import TransportCore

extension VerificationTests {
    /// Same clock, path, 9000-byte pictures and decode cost for all trials.
    /// Compare every frame and ACK, including skipped capture ticks.
    @Test func interactiveScheduleMatchesViewOnly() throws {
        struct Slot: Equatable {
            let id, ack: UInt64
            let pending, rate, fps: Int
            let sync: Bool
            let coded: PixelSize
        }
        func run(_ route: TransportRoute, approved: Bool, moving: Bool) throws -> [Slot] {
            let packets = Locked([Packet]())
            let trace = try Trace()
            let remote = RemoteController(session: 42, trace: trace) { p in
                packets.withLock { $0.append(p) }
                return true
            }
            remote.setGeometry(2)
            try remote.receive(Packet(.pipeline, session: 42, id: 1, body: trace.features.pipeline.local().wire))
            guard let sample = TransportSample(route: route, rttMS: 50, minimumMS: 50, queueMS: 0, loss: 0)
            else { throw CheckError("Invalid parity path") }
            var path = PathController(ceilingMbps: 7, overlay: true)
            var pacer = VideoPacer(), cadence = CaptureCadence(), pointer = PointerFrames()
            var flight = [UInt64](), schedule = [Slot]()
            let size = try PixelSize(2476, 1600)
            for tick in UInt64(1)...180 {
                let now = tick * 1_000_000_000 / 60
                if tick == 31 && approved {
                    try remote.receive(Packet(.grant, session: 42, id: 1, body: words(9, 2)))
                }
                if remote.interactive {
                    pointer.move(moving ? CGPoint(x: 1, y: 0) : .zero)
                    if case .relative(let delta) = pointer.take(at: now, fps: 60) {
                        remote.delta(x: delta.x, y: delta.y)
                    }
                }
                flight.removeAll { $0 <= now }
                if tick % 6 == 1 { path.sample(sample, at: now) }
                let fps = cadence.update(fps: 60, wan: true, kbps: path.targetKbps, at: now)
                let budget = try #require(path.budget)
                let sync = tick == 1
                guard path.admitVideo(pending: flight.count, bytes: flight.count * 9000, backlog: 0,
                                      pacer: &pacer, at: now, sync: sync) else { continue }
                let charged = pacer.charge(9000, budget: budget, at: now, sync: sync)
                try #require(charged)
                let ack = now + budget.durationNS(bytes: 9000) + 50_000_000
                flight.append(ack)
                schedule.append(Slot(id: tick, ack: ack, pending: flight.count, rate: budget.kbps,
                                     fps: fps, sync: sync, coded: try size.fitted(.sharpText)))
            }
            #expect(packets.snapshot.count == (moving ? 150 : 0))
            #expect(packets.snapshot.allSatisfy { PointerMove(packet: $0, barrier: 0) != nil })
            #expect(schedule.count > 60 && schedule.filter(\.sync).count == 1)
            #expect(schedule.allSatisfy { $0.coded == size && $0.rate == 7000 && $0.fps == 60 && $0.pending <= 2 })
            return schedule
        }
        for route in [TransportRoute.direct, .relay, .customRelay] {
            let view = try run(route, approved: false, moving: false)
            #expect(try run(route, approved: true, moving: false) == view)
            #expect(try run(route, approved: true, moving: true) == view)
        }
        var idle = PointerFrames()
        idle.move(CGPoint(x: 1, y: -1))
        idle.move(CGPoint(x: -1, y: 1))
        #expect(!idle.pending)
    }

    @Test func quietPeerCannotReplayTheLastVideoDelay() throws {
        let clear = try #require(TransportSample(route: .relay, rttMS: 50, minimumMS: 50, queueMS: 0, loss: 0))
        let elevated = try #require(TransportSample(route: .relay, rttMS: 90, minimumMS: 50, queueMS: 40, loss: 0))
        var policy = PathController(ceilingMbps: 15, overlay: true)
        policy.sample(clear, at: 0)
        policy.sample(elevated, at: 100_000_000)
        let startingRate = policy.targetKbps
        #expect(startingRate == 7000 && policy.allowsRefinement)
        var congested = policy
        congested.sample(elevated, at: 200_000_000)
        let lowered = congested.targetKbps
        #expect(lowered < startingRate && !congested.allowsRefinement)
        // A deferred still keeps the host active. Only controls cross
        // the link, so every subsequent poll returns the same snapshot.
        for tick in UInt64(3)...20 {
            let now = tick * 100_000_000
            policy.sample(elevated, at: now, videoSent: false)
            congested.sample(elevated, at: now, videoSent: false)
            if tick == 3 { #expect(!congested.allowsRefinement) }
        }
        #expect(policy.targetKbps == startingRate)
        #expect(policy.allowsRefinement)
        #expect(congested.targetKbps == lowered)
        #expect(congested.allowsRefinement)
        #expect(policy.statistics.queueUS == 40_000)
        // A real migration must still reset the route during silence.
        let local = try #require(TransportSample(route: .lan, rttMS: 3, minimumMS: 3, queueMS: 0, loss: 0))
        policy.sample(local, at: 2_100_000_000, videoSent: false)
        #expect(policy.budget == nil && policy.targetKbps == 15_000)
    }

    @Test func peerWriterBackoffUsesDistinctWrites() {
        var pressure = WritePressure()
        func excess(_ frame: UInt64?, _ overdue: Double, _ ms: UInt64) -> Double {
            pressure.excess(frame: frame, overdueMS: overdue, at: ms * 1_000_000)
        }
        #expect(excess(nil, 90, 0) == 0) // an outstanding ACK only
        #expect(excess(1, 17, 50) == 0)
        #expect(excess(1, 34, 67) == 0) // same writer on another tick
        #expect(excess(2, 25, 500) == 0) // unrelated outlier
        #expect(excess(3, 24, 580) == 24)
        #expect(excess(3, 135, 691) == 0) // charge a given frame once
        #expect(excess(4, 15, 720) == 0)
        #expect(excess(5, 20, 1200) == 0)
        #expect(excess(5, 50, 1230) == 50) // stalled transport
    }

    @Test func delayedCreditPreservesPredictedPictures() {
        var pacer = VideoPacer()
        let budget = WANBudget(kbps: 7000)
        let first = pacer.charge(23_905, budget: budget, at: 0)
        #expect(first)
        let tooSoon = pacer.charge(91_879, budget: budget, at: 50_000_000)
        #expect(!tooSoon)
        #expect(pacer.creditTime(bytes: 91_879, budget: budget, at: 50_000_000) == 100_000_000)
        let fits = pacer.charge(91_879, budget: budget, at: 100_000_000)
        #expect(fits)
        #expect(pacer.creditTime(bytes: budget.windowBytes + 1, budget: budget, at: 200_000_000) == nil)
        #expect(!budget.admits(bytes: 31_450, outstanding: 37_022))
        #expect(budget.admits(bytes: 31_450, outstanding: 0))
    }

    @Test func datagramFallbackRequiresPersistentPoorDelivery() {
        var lane = PointerDelivery()
        func poor(_ ms: UInt64, offered: Int = 60, applied: Int = 0, active: Bool = true) -> Bool {
            lane.degraded(offered: offered, applied: applied, active: active, at: ms * 1_000_000)
        }
        #expect(!poor(0) && !poor(399))
        #expect(!poor(400, applied: 15))
        #expect(!poor(600) && !poor(1100, active: false))
        #expect(!poor(1200) && !poor(1700, offered: 8))
        #expect(!poor(2000) && poor(2400, applied: 14))
    }

    @Test func pointerDisplayClockAndProjection() throws {
        for rate in [60, 120] {
            var lane = PointerFrames()
            var ticks = 0
            var distance = CGPoint.zero
            for tick in 0..<240 {
                lane.move(CGPoint(x: 0.25, y: -0.5))
                if case .relative(let d) = lane.take(at: UInt64(tick) * 1_000_000_000 / 240, fps: rate) {
                    ticks += 1
                    distance.x += d.x
                    distance.y += d.y
                }
            }
            #expect(ticks == rate)
            if case .relative(let d) = lane.take(at: 1_000_000_000, fps: rate, edge: true) {
                distance.x += d.x
                distance.y += d.y
            }
            #expect(distance == CGPoint(x: 60, y: -120) && !lane.pending)
        }
        let g = try Geometry(4, width: 2476, height: 1600)
        var cursor = TrackpadCursor(generation: 4)
        let center = try CursorSample(x: 0.5, y: 0.5, width: 1238, height: 800, through: 1)
        cursor.reconcile(center, generation: 4, lastMove: 0, pending: false)
        cursor.move(CGPoint(x: 11, y: -7), logicalWidth: 1, logicalHeight: 1)
        cursor.reconcile(center, generation: 4, lastMove: 2, pending: false)
        #expect(!cursor.correcting)
        for rotation: Turn in [.zero, .clockwise, .half, .counterclockwise] {
            for factor: CGFloat in [1, 2, 3, 4] {
                let viewport = try Viewport(size: CGSize(width: 410, height: 770), geometry: g, rotation: rotation,
                                            zoom: factor, pan: CGSize(width: 5, height: -9))
                let back = try viewport.content(at: #require(cursor.local(in: viewport)))
                #expect(abs(back.x - (0.5 + 11 / 1237.0)) < 1e-8 && abs(back.y - (0.5 - 7 / 799.0)) < 1e-8)
            }
        }
        let other = try Viewport(size: CGSize(width: 770, height: 410), geometry: Geometry(5, width: 1920, height: 1080))
        #expect(cursor.local(in: other) == nil)
        let reply = try CursorSample(x: 0.51, y: 0.49, width: 1238, height: 800, through: 2)
        cursor.reconcile(reply, generation: 4, lastMove: 2, pending: false)
        #expect(cursor.correcting)
        for _ in 1...20 { cursor.step() }
        #expect(!cursor.correcting)
    }

    @Test func hostMotionQueueIsNewestOnly() throws {
        let q = InputDispatch(), started = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        let seen = Locked<[UInt64]>([])
        for id in UInt64(1)...120 {
            let packet = try RemoteAction.relative(Int64(id), 0).message(session: 9, grant: 2, geometry: 3, event: id)
            q.post(.init(packet: packet, barrier: 0, unreliable: true)) { job in
                seen.withLock { $0.append(job.packet.id) }
                if job.packet.id == 1 {
                    started.signal()
                    _ = go.wait(timeout: .now() + 2)
                }
            }
            if id == 1 { try #require(started.wait(timeout: .now() + 1) == .success) }
        }
        go.signal()
        q.edge { seen.withLock { $0.append(121) } }
        #expect(seen.snapshot == [1, 120, 121])
    }

    @Test func inputQueuePreservesReliableModeFences() throws {
        let q = InputDispatch(), started = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0)
        let seen = Locked<[UInt64]>([])
        let apply: @Sendable (InputDispatch.Move) -> Void = { job in
            seen.withLock { $0.append(job.packet.id) }
            if job.packet.id == 1 {
                started.signal()
                _ = go.wait(timeout: .now() + 2)
            }
        }
        func post(_ id: UInt32, absolute: Bool) throws {
            let point = try PointerMove(grant: 2, sequence: id, barrier: 0, absolute: absolute, x: 100, y: 100)
            q.post(.init(packet: try point.motion(session: 9, geometry: 3), barrier: 0, unreliable: false), apply: apply)
        }
        try post(1, absolute: true)
        try #require(started.wait(timeout: .now() + 1) == .success)
        try post(2, absolute: true)
        try post(3, absolute: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(20)) { go.signal() }
        try post(4, absolute: false)
        q.edge { seen.withLock { $0.append(5) } }
        #expect(seen.snapshot == [1, 3, 4, 5])
    }

    @Test func pointerFenceAndModeCutoffs() throws {
        let sink = PanelSink()
        let authority = try InputAuthority(session: 5, geometry: 6, injector: sink, trace: Trace())
        let grant = try authority.enableLocally(now: 10, permitted: true)
        var r = Reader(grant.body)
        let token = try r.read(UInt64.self)
        let edge = try RemoteAction.button(.primary, true).message(session: 5, grant: token, geometry: 6, event: 1)
        let movement = try PointerMove(grant: token, sequence: 3, barrier: 1, absolute: false, x: 128, y: -64)
        let packet = try movement.motion(session: 5, geometry: 6)
        #expect(movement.wire.count == 25)
        #expect(try PointerMove(wire: movement.wire) == movement)
        #expect(PointerMove(packet: packet, barrier: 1) == movement)
        #expect(!authority.receive(packet, now: 11, permitted: true, after: 1))
        #expect(authority.receive(edge, now: 12, permitted: true))
        #expect(authority.receive(packet, now: 13, permitted: true, after: 1))
        #expect(!authority.receive(packet, now: 14, permitted: true))
        let pause = try Packet(.viewerInput, session: 5, id: 4, body: grant.body + Data([0]))
        #expect(authority.receive(pause, now: 15, permitted: true))
        #expect(authority.hostInteractiveAuthorized && !authority.viewerInputEnabled && authority.held == 0)
        #expect(sink.events.snapshot == [.button(.primary, true), .move(2,-1), .button(.primary, false)])
        let resume = try Packet(.viewerInput, session: 5, id: 5, body: grant.body + Data([1]))
        #expect(!authority.receive(resume, now: InputAuthority.ttl + 10, permitted: true))
        #expect(!authority.hostInteractiveAuthorized)
    }
    @Test @MainActor func reliableInputNeverPostsOnTheMainThread() {
        let dispatcher = InputDispatch()
        let flags = Locked([Bool]())
        dispatcher.edge {
            flags.withLock { $0.append(Thread.isMainThread) }
            dispatcher.edge { flags.withLock { $0.append(Thread.isMainThread) } }
        }
        #expect(flags.snapshot == [false, false])
    }

    @Test func captureCadenceRequiresSustainedPathChanges() throws {
        var cadence = CaptureCadence()
        let start: UInt64 = 1_000_000_000
        func fps(_ time: UInt64, _ kbps: Int, wan: Bool = true) -> Int {
            cadence.update(fps: 60, wan: wan, kbps: kbps, at: start + time * 1_000_000)
        }
        #expect(fps(0, 7000) == 60)
        #expect(fps(50, 2400) == 60)
        #expect(fps(150, 3500) == 60)
        #expect(fps(200, 1200) == 60)
        #expect(fps(499, 1200) == 60)
        #expect(fps(500, 1200) == 30)
        #expect(fps(550, 3900) == 30)
        #expect(fps(600, 7000) == 30)
        #expect(fps(1599, 7000) == 30)
        #expect(fps(1600, 7000) == 60)
        #expect(fps(1650, 1200, wan: false) == 60)
        // Maintain decoder compatibility with the earlier v0.4 sender.
        let native = try PixelSize(2476, 1600)
        for preset in ViewingQuality.allCases {
            let q = try QualityStatus(preset: preset, capture: native, coded: native.fitted(preset),
                                     ceilingMbps: preset.ceilingMbps, detail: preset == .dataSaver ? .off : .pending)
            switch preset {
            case .sharpText: #expect(try q.motionSize == PixelSize(1672, 1080))
            case .balanced: #expect(try q.motionSize == PixelSize(1114, 720))
            case .dataSaver: #expect(q.motionSize == nil)
            }
        }
    }

    @Test func stageReadingsAreBoundedAndExpire() throws {
        let trace = try Trace(metrics: SessionMetrics()), f = trace.features
        let t: UInt64 = 3_000_000_000
        f.pipeline.lane(true)
        f.pipeline.frame(since: t, at: t + 2_000_000)
        f.pipeline.frame(since: t + 10_000_000, at: t + 13_000_000)
        f.pipeline.drop()
        f.countVideo(bytes: 125_000, at: t)
        for i in 0..<60 { f.pipeline.pointer(at: t + UInt64(i) * 16_666_667) }
        let host = PipelineSample(datagrams: true, queue: 1, codecUS: 8300, stale: 3, fps: 58, kbps: 500, pointerHz: 48)
        f.pipeline.receive(try PipelineSample(wire: host.wire))
        let current = f.readings(for: .viewer, at: t + 990_000_000)
        #expect(current.host == host && current.stale == 4)
        #expect(current.viewer?.fps == 2 && current.viewer?.codecUS == 2500)
        #expect(current.pointerHz == 60 && current.datagrams)
        #expect(current.lines == ["Encode 8.3 ms · Decode 2.5 ms", "Send queue 1 frame · Stale 4",
                                  "58 fps · 1.00 Mbps · Datagram 60 Hz"])
        f.pipeline.lane(false)
        let quiet = f.readings(for: .viewer, at: t + 2_000_000_000)
        #expect(!quiet.datagrams && quiet.pointerHz == 0 && quiet.viewer?.fps == 0 && quiet.viewer?.kbps == 0)
        var bad = host.wire
        bad[2] = 3
        #expect(throws: Fault.bounds) { try PipelineSample(wire: bad) }
    }

    @Test func immediateCodecAndStaleMetalCommit() throws {
        let spec = try VideoSpec(width: 960, height: 540)
        let video = try SyntheticFrameSource(spec)
        let first = try video.frame(id: 1)
        for preset in [MediaPreset.h264Realtime, .hevcRealtime, .h264LowLatency, .hevcLowLatency] {
            let settings = try VideoSpec(width: 960, height: 540, preset: preset)
            let encoder = try VideoEncoder(settings)
            let sync = try encoder.encode(first, forceIDR: true)
            let r = encoder.readback
            #expect(encoder.attemptedLowLatency && r.realTime == true && r.reordering == false)
            #expect(r.maxDelay == 0 || (r.maxDelay == nil && r.lowLatencyRequested))
            let decoder = try VideoDecoder(#require(encoder.config))
            #expect(VideoDecoder.decodeFlags.isEmpty)
            #expect(try decoder.decode(sync).id == first.id)
            #expect(decoder.hardware == true)
        }
        let renderer = try MetalRenderer()
        let out = try renderer.target(width: spec.width, height: spec.height)
        let mailbox = FrameMailbox()
        mailbox.submit(first)
        let stale = try #require(mailbox.pop())
        let latest = try video.frame(id: 2)
        let accepted = try renderer.draw(stale, to: out, trace: nil, stillCurrent: {
            mailbox.submit(latest)
            return mailbox.isLatest(stale.id)
        })
        #expect(!accepted)
        let next = try #require(mailbox.pop())
        #expect(try renderer.draw(next, to: out, trace: nil, wait: true, stillCurrent: { mailbox.isLatest(next.id) }))
    }
}
#endif
