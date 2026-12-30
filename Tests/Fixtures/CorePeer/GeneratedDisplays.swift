import CoreVideo
import Foundation
@testable import HostCore
import MediaCore
import SharedProtocol

/// Moving 2× landscape and static 1× 4:3 panels on one audio/capture clock.
/// Only built into the two pipe-driven test hosts. Neither source reads a screen.
final class GeneratedDisplays: LiveDisplaySource, AudioFrameSource {
    private let source: any AudioFrameSource
    private let alternate: RawFrame
    private let screen = Locked<UInt32>(1)
    private let picture = Locked<CVPixelBuffer?>(nil)
    var cursor: FrameCursor { source.cursor }
    let canSwitchDisplays = true
    var currentDisplay: UInt32? { screen.snapshot }
    var onDisplayLoss: (() -> Void)?
    var needsDisplayRepair: Bool { false }

    init(source: any AudioFrameSource, alternate: RawFrame) {
        self.source = source
        self.alternate = alternate
    }
    func inventory(preferred: UInt32?) async throws -> DisplayInventory {
        try DisplayDescriptor.inventory([
            DisplayDescriptor(id: 1, bounds: CGRect(x: 0, y: 0, width: 480, height: 270), scale: 2, builtIn: true),
            DisplayDescriptor(id: 2, bounds: CGRect(x: -1024, y: 0, width: 1024, height: 768), scale: 1, builtIn: false),
        ], primary: 1, current: currentDisplay, preferred: preferred)
    }
    func activate(_ display: DisplayInfo, spec: VideoSpec) async throws {
        guard display.id == 1 || display.id == 2 else { throw Fault.format }
        if display.id == 2 {
            var buffer = alternate.pixel
            if !spec.matches(buffer) {
                let scaler = try DisplayScaler(spec, format: CVPixelBufferGetPixelFormatType(buffer))
                guard let output = try scaler.convert(buffer) else { throw Fault.hardware }
                buffer = output
            }
            picture.withLock { $0 = buffer }
        }
        screen.withLock { $0 = display.id }
    }
    func resumeVideo() {}
    func setAudioSink(_ sink: ((StereoBlock) -> Void)?) { source.setAudioSink(sink) }
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        try await source.start(deliver: { [screen, alternate, picture] frame in
            deliver(screen.snapshot == 1 ? frame :
                RawFrame(id: frame.id, pixel: picture.snapshot ?? alternate.pixel, displayNS: frame.displayNS))
        }, failure: failure)
    }
    func stop() async { await source.stop() }
}
