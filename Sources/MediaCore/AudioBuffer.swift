import Foundation
import SharedProtocol

/// A producer supplies exactly 10 ms at a time. The render callback can ask for
/// any number of frames. Never wait for the decoder or allocate on that callback.
public final class AudioJitterBuffer: @unchecked Sendable {
    public static let maximumMS = 60
    private static let capacity = OpusPacket.rate * maximumMS / 1000
    private static let target = OpusPacket.frames * 2
    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: capacity * 2)
    private var stamps = [UInt64](repeating: 0, count: capacity / OpusPacket.frames)
    private var head = 0, count = 0
    private var highWater = capacity
    public func constrainForWAN() {
        lock.withLock {
            highWater = OpusPacket.frames * 4
            if count > highWater { clear() }
        }
    }
    private var playing = false, muted = false, closed = false
    private var volume: Float = 1
    private var played: UInt64 = 0, nonSilent: UInt64 = 0
    public var outputCounts: (rendered: UInt64, audible: UInt64) {
        lock.withLock { (played, nonSilent) }
    }
    public init() {}
    public var silent: Bool { lock.withLock { muted || volume == 0 } }
    public var depthMS: Int { lock.withLock { count * 1000 / OpusPacket.rate } }
    public var renderedFrames: UInt64 { lock.withLock { played } }
    public func set(muted: Bool, volume: Float) {
        lock.withLock {
            self.muted = muted
            self.volume = volume.isFinite ? min(1, max(0, volume)) : 0
            if muted || self.volume == 0 { clear() }
        }
    }
    private func clear() {
        head = 0
        count = 0
        playing = false
    }
    public func reset() { lock.withLock { clear() } }
    public func close() {
        lock.withLock {
            closed = true
            clear()
        }
    }

    /// Return the number of discarded 10 ms packets, rounding partial packets up.
    @discardableResult public func push(_ block: StereoBlock) -> Int {
        lock.withLock {
            guard !muted, volume > 0, !closed else { return 0 }
            var dropped = 0
            if count + OpusPacket.frames > highWater {
                let discard = count - (Self.target - OpusPacket.frames)
                dropped = (discard + OpusPacket.frames - 1) / OpusPacket.frames
                head = (head + discard) % Self.capacity
                count -= discard
            }
            var index = (head + count) % Self.capacity
            // The write cursor advances in whole packets even if reads are partial.
            stamps[index / OpusPacket.frames] = block.timestamp
            for n in 0..<OpusPacket.frames {
                ring[2 * index] = block.interleaved[2 * n]
                ring[2 * index + 1] = block.interleaved[2 * n + 1]
                index = (index + 1) % Self.capacity
            }
            count += OpusPacket.frames
            if count >= Self.target { playing = true }
            return dropped
        }
    }
    /// Timestamp of the first packet consumed, for offline timing only.
    @discardableResult public func render(
        left: UnsafeMutableBufferPointer<Float>, right: UnsafeMutableBufferPointer<Float>
    ) -> UInt64? {
        left.update(repeating: 0)
        right.update(repeating: 0)
        guard lock.try() else { return nil }
        defer { lock.unlock() }
        guard playing, !muted, !closed else { return nil }
        let first = stamps[head / OpusPacket.frames]
        let n = min(left.count, right.count, count)
        var signal = 0
        for i in 0..<n {
            left[i] = volume * ring[2 * head]
            right[i] = volume * ring[2 * head + 1]
            if max(abs(left[i]), abs(right[i])) > 0.00001 { signal += 1 }
            head = (head + 1) % Self.capacity
        }
        count -= n
        played &+= UInt64(n)
        nonSilent &+= UInt64(signal)
        if count == 0 { playing = false }
        return n > 0 ? first : nil
    }
}

/// Optional. A source that cannot supply this format continues video-only.
public protocol AudioFrameSource: FrameSource {
    func setAudioSink(_ sink: ((StereoBlock) -> Void)?)
}
