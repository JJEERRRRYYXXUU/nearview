#if canImport(Testing) && os(macOS)
import ClientCore
import CoreVideo
import Foundation
@testable import HostCore
import InputCore
import MediaCore
import SharedProtocol
import ScreenCaptureKit
import Testing
import TransportCore
import Verification

/// Only the screen source and OS input sink are synthetic. Each activation
/// offers exactly one static surface, so a missed IDR cannot hide behind motion.
final class TestPanels: LiveDisplaySource, AudioFrameSource {
    final class Canvas: FrameSource {
        let cursor = FrameCursor()
        let deliver = Locked<((RawFrame) -> Void)?>(nil)
        func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
            self.deliver.withLock { $0 = deliver }
        }
        func stop() async { deliver.withLock { $0 = nil } }
    }
    let canvas = Canvas()
    lazy var tone = ToneSource(video: canvas)
    var cursor: FrameCursor { canvas.cursor }
    let canSwitchDisplays = true
    var needsDisplayRepair: Bool { false }
    private let loss = Locked<(() -> Void)?>(nil)
    var onDisplayLoss: (() -> Void)? {
        get { loss.snapshot }
        set { loss.withLock { $0 = newValue } }
    }
    private let active = Locked<UInt32>(1)
    var currentDisplay: UInt32? { active.snapshot }
    let starts = Locked(0), stops = Locked(0)
    let catalog = Locked([
        DisplayDescriptor(id: 2, bounds: CGRect(x: -1024, y: -80, width: 1024, height: 768), scale: 1, builtIn: false),
        DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 480, height: 270), scale: 2, builtIn: true),
        DisplayDescriptor(id: 3, bounds: CGRect(x: 480, y: 0, width: 960, height: 540), scale: 1, builtIn: false),
    ])
    let pixels: [UInt32: CVPixelBuffer]
    init() throws {
        let wide = try SyntheticFrameSource(VideoSpec(width: 960, height: 540)).frame(id: 1).pixel
        let other = try SyntheticFrameSource(VideoSpec(width: 1024, height: 768)).frame(id: 2).pixel
        pixels = [1: wide, 2: other, 3: wide]
    }
    func setAudioSink(_ sink: ((StereoBlock) -> Void)?) { tone.setAudioSink(sink) }
    func inventory(preferred: UInt32?) async throws -> DisplayInventory {
        try DisplayDescriptor.inventory(catalog.snapshot, primary: 1, current: currentDisplay, preferred: preferred)
    }
    func activate(_ display: DisplayInfo, spec: VideoSpec) async throws {
        guard let pixel = pixels[display.id], spec.matches(pixel) else { throw Fault.format }
        active.withLock { $0 = display.id }
    }
    func resumeVideo() {
        guard let callback = canvas.deliver.snapshot, let pixel = pixels[active.snapshot],
            let id = cursor.next(changed: true) else { return }
        callback(RawFrame(id: id, pixel: pixel))
    }
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        starts.withLock { $0 += 1 }
        try await tone.start(deliver: deliver, failure: failure)
        resumeVideo()
    }
    func stop() async {
        stops.withLock { $0 += 1 }
        await tone.stop()
    }
}

final class PanelSink: InputInjector {
    let events = Locked([Injection]())
    func apply(_ event: Injection) -> Bool {
        events.withLock { $0.append(event) }
        return true
    }
}

extension VerificationTests {
    @Test func liveDisplayStreamSurvivesResizeSameSizeAndUnplug() throws {
        let source = try TestPanels()
        let a = try DeviceIdentity.ephemeral(), b = try DeviceIdentity.ephemeral()
        let tx = try Trace(), rx = try Trace()
        let host = try Publisher(source: source, spec: VideoSpec(width: 960, height: 540),
                                 lan: .loopbackOnly, port: 0, identity: a, peer: b.pin, trace: tx)
        let port = Locked<UInt16?>(nil), inventory = Locked<DisplayInventory?>(nil)
        let switched = Locked([DisplaySwitched]()), views = Locked([Geometry]())
        let labels = Locked([String]())
        host.onActiveDisplay = { value in labels.withLock { $0.append(value) } }
        let sink = PanelSink()
        let ledger = Locked<InputAuthority?>(nil)
        host.onDisplayChange = { ledger.snapshot?.revoke(.geometry, terminal: true) }
        host.onListening = { value in port.withLock { $0 = value } }
        host.start()
        defer { host.stop() }
        func wait(_ line: UInt = #line, until done: () -> Bool) throws {
            let deadline = Mono.ns + 6_000_000_000
            while !done() {
                guard Mono.ns < deadline else { throw CheckError("display timeout at line \(line)") }
                Thread.sleep(forTimeInterval: 0.005)
            }
        }
        try wait { port.snapshot != nil }
        let viewer = try Receiver(host: LAN.loopbackOnly.address, port: #require(port.snapshot),
                                  identity: b, peer: a.pin, trace: rx, offersInput: true, deviceAudio: false)
        // One response per extension on the primary LAN stream, in order.
        // No grant (including the retired geometry sent below) may reach this callback.
        let expected = [PipelineSample.middleButtonReply] +
            (TrackpadContacts.available ? [PipelineSample.macTrackpadReply] : [])
        let offers = Locked([UInt64]())
        viewer.onControl = { packet in
            guard packet.kind == .pipeline, try !PipelineSample(wire: packet.body).datagrams else { throw Fault.stale }
            offers.withLock { $0.append(packet.id) }
        }
        viewer.onDisplays = { value in inventory.withLock { $0 = value } }
        viewer.onSwitched = { value in switched.withLock { $0.append(value) } }
        viewer.onView = { value in views.withLock { $0.append(value) } }
        viewer.start()
        defer { viewer.stop() }
        try wait { host.controlDisplay == 1 && inventory.snapshot != nil && rx.total(.audioDecode) >= 4 }
        let original = host.session, oldGeometry = host.geometry.generation
        #expect(original == viewer.session && host.negotiated.contains([.multiDisplay, .audioOpusV1]))
        #expect(inventory.snapshot?.displays.map(\.id) == [1, 2, 3])
        #expect(!viewer.selectDisplay(1) && !viewer.selectDisplay(99))
        let authority = try InputAuthority(session: original, geometry: host.geometry.generation, injector: sink, trace: tx)
        ledger.withLock { $0 = authority }
        let control = RemoteController(session: original, trace: rx) { packet in
            authority.receive(packet, now: Mono.ns, permitted: true)
        }
        control.setGeometry(host.geometry.generation)
        try control.receive(authority.enableLocally(now: Mono.ns, permitted: true))
        try #require(control.submit(.key(227, true)) && control.submit(.button(.primary, true)))
        let start = rx.total(.audioDecode)
        try #require(viewer.selectDisplay(2))
        try wait { host.controlDisplay == 2 && inventory.snapshot?.active.id == 2 && switched.snapshot.count == 1 }
        #expect(sink.events.snapshot == [.key(227, true), .button(.primary, true), .button(.primary, false), .key(227, false)])
        #expect(authority.held == 0 && authority.lastCutoff == .geometry && authority.releaseFailures == 0)
        #expect(viewer.videoSpec?.width == 1024 && viewer.videoSpec?.height == 768)
        // Emulate a late feedback packet after geometry on the other lane.
        try host.send(.grant, id: nonce(), body: words(nonce(), oldGeometry))
        source.catalog.withLock { $0.removeAll { $0.id == 2 } }
        source.onDisplayLoss?()
        try wait { host.controlDisplay == 1 && inventory.snapshot?.displays.count == 2 && switched.snapshot.count == 2 }
        #expect(!viewer.selectDisplay(2))
        try #require(viewer.selectDisplay(3))
        try wait { host.controlDisplay == 3 && switched.snapshot.count == 3 && rx.total(.audioDecode) > start + 5 }
        #expect(!host.waitingForPicture)
        #expect(offers.snapshot == expected)
        #expect(host.supportsTrackpad == TrackpadContacts.available)
        #expect(viewer.supportsPause && !viewer.negotiated.contains(.feedbackStreamV1))
        #expect(labels.snapshot == ["Display 1 (Built-in)", "Display 2", "Display 1 (Built-in)", "Display 2"])
        #expect(switched.snapshot.map(\.id) == [2, 1, 3])
        #expect(switched.snapshot.map(\.scaleFactor) == [1, 2, 1])
        #expect(views.snapshot.map(\.width) == [960, 1024, 960, 960])
        #expect(Set(views.snapshot.map(\.generation)).count == 4)
        #expect(viewer.active && host.session == original && source.starts.snapshot == 1 && source.stops.snapshot == 0)
        #expect(rx.total(.decoded) >= 4 && rx.total(.audioUnavailable) == 0 && tx.total(.audioUnavailable) == 0)
    }

    @Test func streamUpdatesKeepAudioAndUseTargetBackingPixels() async throws {
        final class Recorder: DisplayStreamUpdates {
            var log = [String]()
            var rejectFilter = false
            func updateContentFilter(_ target: UInt32) async throws {
                log.append("filter \(target)")
                if rejectFilter { throw Fault.stale }
            }
            func updateConfiguration(_ config: SCStreamConfiguration) async throws {
                log.append("config \(config.width) \(config.height)")
            }
        }
        let display = try DisplayDescriptor(
            id: 4, bounds: CGRect(x: -1512, y: 60, width: 1512, height: 982), scale: 2, builtIn: true
        ).info(primary: 1, active: 4)
        let config = SCStreamConfiguration()
        config.width = 1920
        config.height = 1080
        config.capturesAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        let stream = Recorder()
        try await display.install(on: stream, filter: display.id, config: config)
        #expect(stream.log == ["filter 4", "config 3024 1964"])
        #expect(config.capturesAudio && config.sampleRate == 48_000 && config.channelCount == 2)
        #expect(config.excludesCurrentProcessAudio)
        stream.rejectFilter = true
        do {
            try await display.install(on: stream, filter: display.id, config: config)
            Issue.record("Failed filter installed a new configuration")
        } catch Fault.stale {}
        #expect(stream.log == ["filter 4", "config 3024 1964", "filter 4"])
    }

    @Test func mixedDPIUsesGlobalLogicalBoundsAndBoundedVideo() throws {
        let panel = DisplayDescriptor(id: 8, bounds: CGRect(x: -1728, y: -77, width: 1728, height: 1117),
                                      scale: 2, builtIn: true)
        let info = try panel.info(primary: 8, active: 8)
        #expect(info.pixelWidth == 3456 && info.pixelHeight == 2234)
        let video = try info.video(like: VideoSpec())
        #expect(video.width <= 1920 && video.height <= 1080 && video.width % 2 == 0 && video.height % 2 == 0)
        var pointer = try DisplayPointer(bounds: panel.bounds)
        let first = try ContentPoint(x: 0, y: 0, generation: 1), last = try ContentPoint(x: 1, y: 1, generation: 1)
        #expect(pointer.position(first) == CGPoint(x: -1728, y: -77))
        #expect(pointer.position(last) == CGPoint(x: -1, y: 1039))
        pointer.submitted(CGPoint(x: 90, y: 1119), at: 1)
        #expect(pointer.current(at: 2, sample: { nil }) == pointer.position(last))
        let source = try SyntheticFrameSource(VideoSpec(width: 1280, height: 720)).frame(id: 1)
        let target = try VideoSpec(width: 960, height: 540)
        let scaler = try DisplayScaler(target, format: target.pixelType)
        var images = try (0..<5).map { _ in try #require(try scaler.convert(source.pixel)) }
        #expect(images.allSatisfy { target.matches($0) })
        // Optimized builds can return all five buffers to the pool at
        // their last use. Hold them until the sixth allocation is tested.
        let sixth = try withExtendedLifetime(images) { try scaler.convert(source.pixel) }
        #expect(sixth == nil)
        images.removeAll()
        #expect(try scaler.convert(source.pixel) != nil)
    }
}
#endif
