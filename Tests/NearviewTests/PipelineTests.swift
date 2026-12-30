#if canImport(Testing)
import ClientCore
import Foundation
@testable import HostCore
import InputCore
import MediaCore
import Verification
import SharedProtocol
import Testing
import TransportCore

extension VerificationTests {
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
    @Test func motionPressureAndStillDeadline() throws {
        var pressure = MotionBudget()
        let t: UInt64 = 3_000_000_000
        pressure.input(at: t)
        pressure.observe(costNS: 80_000_000, fps: 60, at: t + 1)
        #expect(!pressure.constrained(at: t + 2))
        pressure.input(at: t + 16_000_000)
        for i in 1...2 {
            let stamp = t + UInt64(i) * 17_000_000
            pressure.observe(costNS: 18_000_000, fps: 60, at: stamp)
            #expect(pressure.constrained(at: stamp) == (i == 2))
        }
        let active = t + 50_000_000
        pressure.input(at: active)
        #expect(pressure.rate(7000, preset: .sharpText, at: active) == 5950)
        #expect(pressure.rate(7000, preset: .balanced, at: active) == 5250)
        #expect(pressure.rate(7000, preset: .dataSaver, at: active) == 4550)
        #expect(pressure.cadence(60, wan: false, kbps: 7000, at: active) == 60)
        #expect(pressure.cadence(60, wan: true, kbps: 7000, at: active) == 30)
        var cadence = VideoCadence(features: [.staticTextRefineV1, .idlePowerSaveV1])
        let woke = cadence.activity(dirty: true, at: active)
        #expect(woke)
        let deadline = active + VideoCadence.restoredDwellNS
        #expect(cadence.restoredDeadline == deadline)
        #expect(cadence.due(at: deadline - 1, restored: true) == .wait)
        #expect(cadence.due(at: deadline, restored: true) == .refine)
        #expect(cadence.due(at: deadline) == .wait)
        cadence.refined()
        #expect(cadence.restoredDeadline == nil)
        let still = active + VideoCadence.dwellNS
        #expect(pressure.cadence(60, wan: true, kbps: 7000, at: still) == 60)
        #expect(pressure.cadence(60, wan: true, kbps: 1200, at: still) == 30)
        #expect(pressure.rate(7000, preset: .sharpText, at: still) == 7000)
        pressure.endDrag()
        #expect(!pressure.constrained(at: active + 1))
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
