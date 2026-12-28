#if os(macOS)
import Foundation
import MediaCore
import SharedProtocol

/// Synthetic marker and video for audio tests. Never capture the system output.
public final class ToneSource: AudioFrameSource, @unchecked Sendable {
    public let video: FrameSource
    public var cursor: FrameCursor { video.cursor }
    private let queue = DispatchQueue(label: "nearview.verification.tone", qos: .userInitiated)
    private let sink = Locked<((StereoBlock) -> Void)?>(nil)
    private let timer = Locked<DispatchSourceTimer?>(nil)
    private let marker: [Float]
    private let silent = Locked(false)
    public func pauseTone(_ paused: Bool) { silent.withLock { $0 = paused } }
    public init(video: FrameSource) {
        self.video = video
        var samples = [Float]()
        for i in 0..<OpusPacket.frames {
            // Two integer-cycle tones at distinct frequencies.
            let phase = Double(i) * 2 * .pi / Double(OpusPacket.rate)
            samples += [Float(sin(phase * 1000) * 0.15), Float(sin(phase * 500) * 0.08)]
        }
        marker = samples
    }
    public func setAudioSink(_ sink: ((StereoBlock) -> Void)?) { self.sink.withLock { $0 = sink } }
    public func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws {
        try await video.start(deliver: deliver, failure: failure)
        guard sink.snapshot != nil else { return }
        let clock = DispatchSource.makeTimerSource(queue: queue)
        clock.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .microseconds(250))
        clock.setEventHandler { [weak self] in
            guard let self, !self.silent.snapshot, let block = try? StereoBlock(self.marker, timestamp: Mono.ns) else {
                return
            }
            self.sink.snapshot?(block)
        }
        timer.withLock { $0 = clock }
        clock.resume()
    }
    public func stop() async {
        timer.withLock {
            $0?.cancel()
            $0 = nil
        }
        setAudioSink(nil)
        await video.stop()
    }
    deinit { timer.snapshot?.cancel() }
}
#endif
