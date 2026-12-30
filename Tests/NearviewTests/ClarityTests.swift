#if canImport(Testing) && os(macOS)
import ClientCore
import CoreVideo
import Foundation
@testable import HostCore
import MediaCore
import InputCore
import SharedProtocol
import Testing
import TransportCore
import Verification

/// A single still backing buffer, scaled once by the production transfer
/// session. A silent source makes missed wakeups and duplicate passes visible.
private final class RetinaSource: ResizableSource {
    let cursor = FrameCursor()
    let backingSize = try! PixelSize(2560, 1440)
    private let frame: RawFrame
    private let sink = Locked<((RawFrame) -> Void)?>(nil)
    private let surface: Locked<CVPixelBuffer>
    let changes = Locked(0)
    var trace: Trace?

    init(_ spec: VideoSpec) throws {
        let native = try PixelSize(2560, 1440).spec(like: spec, quality: .sharpText)
        frame = try SyntheticFrameSource(native).frame(id: 1)
        guard let scaled = try DisplayScaler(spec, format: spec.pixelType).convert(frame.pixel) else { throw Fault.capacity }
        surface = Locked(scaled)
    }
    func resize(_ spec: VideoSpec) async throws {
        guard let next = try spec.matches(frame.pixel) ? frame.pixel :
            DisplayScaler(spec, format: spec.pixelType).convert(frame.pixel) else { throw Fault.capacity }
        surface.withLock { $0 = next }
        changes.withLock { $0 += 1 }
    }
    func resumeVideo() {
        if let deliver = sink.snapshot, let id = cursor.next(changed: true) {
            trace?.mark(.captured, id)
            deliver(RawFrame(id: id, pixel: surface.snapshot))
        }
    }
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        sink.withLock { $0 = deliver }
        resumeVideo()
    }
    func stop() async { sink.withLock { $0 = nil } }
}

extension VerificationTests {
    @Test func liveQualityChangesAndLegacySizes() throws {
        let base = try VideoSpec(mbps: 20)
        func session(_ initial: ViewingQuality?) throws {
            let source = try RetinaSource(base)
            let a = try DeviceIdentity.ephemeral(), b = try DeviceIdentity.ephemeral()
            let tx = try Trace(retain: 4000, metrics: SessionMetrics())
            let rx = try Trace(retain: 4000, metrics: SessionMetrics())
            source.trace = tx
            let host = try Publisher(source: source, spec: base, lan: .loopbackOnly,
                                     port: 0, identity: a, peer: b.pin, trace: tx, preferHEVC: true)
            let port = Locked<UInt16?>(nil)
            host.onListening = { number in port.withLock { $0 = number } }
            host.start()
            defer { host.stop() }
            func wait(_ note: String, until condition: () -> Bool) throws {
                let deadline = Mono.ns + 7_000_000_000
                while !condition() {
                    if Mono.ns > deadline {
                        throw CheckError("Quality timeout \(note) at \(tx.total(.f4)) sent, \(rx.total(.decoded)) decoded, \(tx.total(.refinementSkipped)) missed")
                    }
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            try wait("bind") { port.snapshot != nil }
            let viewer = try Receiver(host: LAN.loopbackOnly.address, port: #require(port.snapshot), identity: b,
                                      peer: a.pin, trace: rx, viaOverlay: true, deviceAudio: false,
                                      preferredQuality: initial)
            defer { viewer.stop() }
            viewer.start()
            try wait("first frame") { rx.total(.decoded) > 0 && !host.waitingForPicture }
            guard initial != nil else {
                #expect(viewer.quality == nil && host.spec.width == 1920 && source.changes.snapshot == 0)
                #expect(!viewer.selectQuality(.sharpText))
                return
            }
            var count = 0
            for preset in [ViewingQuality.sharpText, .dataSaver, .balanced, .sharpText] {
                if count > 0 { try #require(viewer.selectQuality(preset)) }
                let expected = try source.backingSize.fitted(preset)
                if preset != .dataSaver { count += 1 }
                try wait(preset.label) {
                    viewer.quality?.preset == preset && viewer.videoSpec?.width == expected.width
                        && viewer.videoSpec?.height == expected.height && !host.waitingForPicture
                        && viewer.quality?.detail == (preset == .dataSaver ? .off : .refined)
                        && tx.total(.refined) == count && tx.features.local().idle
                }
                #expect(host.session == viewer.session && host.targetKbps <= preset.ceilingMbps * 1000)
                #expect(host.spec.mbps == preset.ceilingMbps && host.hardware == true && viewer.hardware == true)
                #expect(!viewer.selectQuality(preset))
                #expect(viewer.quality?.coded == expected && viewer.quality?.capture == source.backingSize)
                #expect(rx.features.quality.snapshot == tx.features.quality.snapshot)
                let snapshot = try #require(rx.metrics?.snapshot(for: .viewer))
                let report = SessionReport.markdown(snapshot, environment: ReportEnvironment(
                    version: .init(majorVersion: 15, minorVersion: 0, patchVersion: 0),
                    brand: "Omit this", screenRecording: false, accessibility: false, thermal: .nominal))
                #expect(report.contains("Capture \(source.backingSize.label) · Decode \(expected.label)"))
                #expect(report.contains(preset.label) && report.contains("Recent video"))
                #expect(report.contains(preset == .dataSaver ? "Refinement off" : "Text refined"))
                #expect(!report.contains("Omit this") && !report.contains(LAN.loopbackOnly.address))
            }
            #expect(tx.total(.refined) == 3 && tx.total(.refinementSkipped) == 0)
            #expect(rx.total(.decoded) == 7 && source.changes.snapshot == 4)
            #expect(!host.offersDisplaySwitching && !viewer.selectDisplay(1))
            if let motion = tx.samples.first(where: { $0.stage == .f3 }),
               let sharp = tx.samples.first(where: { $0.stage == .refined }) {
                print("First WAN still pass in ms", Double(sharp.ns - motion.ns) / 1e6)
                #expect(sharp.ns >= motion.ns + 140_000_000 && sharp.ns <= motion.ns + 400_000_000)
            }
        }
        try session(nil)
        try session(.sharpText)
    }

    @Test func retinaZoomAndRedraw() throws {
        let geometry = try Geometry(1, width: 2560, height: 1600)
        for screen in [CGSize(width: 393, height: 607), CGSize(width: 710, height: 287)] {
            for zoom: CGFloat in [1, 1.25, 2, 3, 4] {
                for scale: CGFloat in [2, 3] {
                    let viewport = try Viewport(size: screen, geometry: geometry, zoom: zoom,
                                                pan: CGSize(width: 32.5, height: -44))
                    let layout = try #require(RetinaLayout(bounds: CGRect(origin: .zero, size: screen),
                                                           content: viewport.frame, scale: scale))
                    #expect(layout.pixels.width <= screen.width * scale)
                    #expect(layout.pixels.height <= screen.height * scale)
                    #expect(layout.pixels.width == layout.pixels.width.rounded())
                    #expect(layout.pixels.height == layout.pixels.height.rounded())
                    #expect(abs(layout.frame.width * scale - layout.pixels.width) < 0.001)
                    #expect(abs(layout.frame.height * scale - layout.pixels.height) < 0.001)
                    #expect(abs(layout.source.minX * viewport.frame.width + viewport.frame.minX - layout.frame.minX) <= 1 / scale)
                    #expect(abs(layout.source.minY * viewport.frame.height + viewport.frame.minY - layout.frame.minY) <= 1 / scale)
                    if zoom == 1 { #expect(layout.source == CGRect(x: 0, y: 0, width: 1, height: 1)) }
                }
            }
        }
        let frame = try SyntheticFrameSource(VideoSpec(width: 960, height: 540)).frame(id: 1)
        let box = FrameMailbox(), trace = try Trace()
        let first = DispatchSemaphore(value: 0), repainted = DispatchSemaphore(value: 0)
        let pump = PresentationPump(inbox: box, trace: trace, redraw: {
            { still, _ in
                #expect(still.id == frame.id)
                repainted.signal()
                return true
            }
        }) {
            { _, done in first.signal(); done(true); return true }
        }
        defer { pump.stop() }
        pump.setVisible(true)
        box.submit(frame)
        try #require(first.wait(timeout: .now() + 1) == .success)
        pump.layoutChanged()
        try #require(repainted.wait(timeout: .now() + 1) == .success)
        #expect(box.pendingID == nil && box.dropped == 0)
        box.reset()
        pump.layoutChanged()
        #expect(repainted.wait(timeout: .now() + 0.04) == .timedOut)
    }

    @Test func qualityBoundsAndRecentVideo() throws {
        let large = try Geometry(77, width: 2560, height: 1600)
        let reply = try Packet(.accepted, session: 123, id: 1, body: large.wire + Capabilities.known.wire)
        #expect(throws: Fault.unsupported) { try WireRevision.current.parse(reply, offered: .known) }
        #expect(throws: Fault.unsupported) { try WireRevision.current.reply(session: 123, geometry: large, selected: .known) }
        let bytes = Data([1, 11, 64, 7, 8, 10, 0, 6, 64, 20, 3])
        let decoded = try QualityStatus(wire: bytes)
        #expect(decoded.wire == bytes && decoded.preset == .sharpText && decoded.detail == .refined)
        for (index, value) in [(0, 0), (0, 2), (1, 0), (3, 0), (5, 9), (8, 65), (9, 30), (9, 8), (10, 0), (10, 5)] {
            var invalid = bytes
            invalid[index] = UInt8(value)
            #expect(throws: Fault.self) { try QualityStatus(wire: invalid) }
        }
        let meter = FeatureMeter()
        #expect(meter.videoKbps(at: 0) == nil)
        for i in 0..<10 { meter.countVideo(bytes: 87_500, at: UInt64(i) * 100_000_000) }
        #expect(meter.videoKbps(at: 999_999_999) == 7000)
        #expect(meter.videoKbps(at: 1_000_000_000) == 6300)
        #expect(meter.videoKbps(at: 2_000_000_000) == 0)
    }

    @Test func retinaAspectAndPresetBounds() throws {
        let retina = try PixelSize(2880, 1800)
        #expect(try retina.fitted(nil) == PixelSize(1728, 1080))
        #expect(try retina.fitted(.sharpText) == PixelSize(2560, 1600))
        #expect(try retina.fitted(.balanced) == PixelSize(1728, 1080))
        #expect(try retina.fitted(.dataSaver) == PixelSize(1152, 720))
        #expect(try PixelSize(3840, 2160).fitted(.sharpText) == PixelSize(2560, 1440))
        #expect(try PixelSize(2160, 3840).fitted(.sharpText) == PixelSize(1440, 2560))
        #expect(try PixelSize(900, 700).fitted(.sharpText) == PixelSize(900, 700))
        for preset in ViewingQuality.allCases {
            for original in [retina, try PixelSize(3024, 1964), try PixelSize(1511, 981), try PixelSize(5120, 2160)] {
                let size = try original.fitted(preset)
                #expect(PixelSize.validVideo(size.width, size.height))
                #expect(size.width <= original.width && size.height <= original.height)
                let error = abs(size.height * original.width - size.width * original.height)
                #expect(error <= original.width + original.height)
            }
        }
        #expect(!PixelSize.validVideo(2562, 1600) && !PixelSize.validVideo(1602, 1602))
    }

    @Test func hardwareTextPass() throws {
        for preset in [MediaPreset.h264Realtime, .hevcRealtime] {
            let spec = try VideoSpec(width: 2560, height: 1600, mbps: 20, preset: preset)
            let source = try SyntheticFrameSource(spec)
            let frame = try source.frame(id: 1)
            for kbps in [7000, 1200, 20000] {
                let budget = WANBudget(kbps: kbps)
                var tuning = EncoderTuning()
                tuning.wanBudget = budget
                let encoder = try VideoEncoder(spec, tuning: tuning)
                let original = try encoder.encode(frame, forceIDR: true)
                let candidate = try BoundedVideo.fit(original, frame: frame, encoder: encoder,
                                                 budget: budget, refinement: false)
                let first = try #require(candidate)
                let decoder = try VideoDecoder(#require(encoder.config))
                let initial = try decoder.decode(first)
                let before = try Fidelity(source: frame.pixel, decoded: initial.pixel)
                let next = RawFrame(id: 2, pixel: frame.pixel)
                let sharp = try encoder.refine(next, activeRate: max(1, kbps / 1000))
                let decoded = try decoder.decode(sharp)
                let after = try Fidelity(source: frame.pixel, decoded: decoded.pixel)
                print("Text", preset.rawValue, kbps, original.bytes.count, first.bytes.count,
                      sharp.bytes.count, budget.refinementBytes, before.edgeMAE, after.edgeMAE,
                      before.psnrDB, after.psnrDB)
                let properties = encoder.readback
                #expect(properties.profileMatches && properties.averageBitRate == kbps * 1000)
                #expect(properties.keyFrameInterval == spec.fps * 6)
                if let value = properties.quality { #expect(value == -1 || (0...1).contains(value)) }
                if let window = properties.windowBytes { #expect(window == budget.windowBytes) }
                #expect(properties.hardware == true && decoder.hardware == true)
                #expect(properties.realTime == true && properties.reordering == false)
                #expect(first.bytes.count <= budget.pictureBytes && sharp.bytes.count <= budget.refinementBytes)
                #expect(try BoundedVideo.fit(sharp, frame: next, encoder: encoder,
                                            budget: budget, refinement: true) != nil)
                if kbps >= 7000 {
                    #expect(after.edgeMAE < before.edgeMAE && after.psnrDB > before.psnrDB)
                }
            }
        }
    }
}
#endif
