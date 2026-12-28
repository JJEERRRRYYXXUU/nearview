import AudioToolbox
import Foundation
import SharedProtocol

public struct StereoBlock: Sendable {
    public let interleaved: [Float]
    public let timestamp: UInt64
    public init(_ interleaved: [Float], timestamp: UInt64) throws {
        guard interleaved.count == OpusPacket.frames * OpusPacket.channels, timestamp != 0 else { throw Fault.bounds }
        self.interleaved = interleaved
        self.timestamp = timestamp
    }
}

/// The input pointer and optional VBR description remain valid for the entire
/// synchronous fill. Never use an empty successful callback as a live-stream gap.
private struct ConverterFeed {
    var bytes: UnsafeMutableRawPointer
    var packets: UInt32
    var stride: Int
    var description: UnsafeMutablePointer<AudioStreamPacketDescription>?
}
private let needsInput: OSStatus = 0x6e76_696e
private let feed: AudioConverterComplexInputDataProc = { _, requested, buffers, descriptions, context in
    guard let context else { return kAudio_ParamError }
    let state = context.assumingMemoryBound(to: ConverterFeed.self)
    let n = min(state.pointee.packets, requested.pointee)
    requested.pointee = n
    guard n > 0 else { return needsInput }
    let length = Int(n) * state.pointee.stride
    buffers.pointee.mNumberBuffers = 1
    buffers.pointee.mBuffers = AudioBuffer(
        mNumberChannels: 2, mDataByteSize: UInt32(length), mData: state.pointee.bytes)
    descriptions?.pointee = state.pointee.description
    state.pointee.packets -= n
    state.pointee.bytes += length
    return noErr
}

/// One converter per direction per session. Calls are serialized on that
/// direction's audio queue. No container, file, third-party codec or priming pad.
public final class OpusCodec {
    public enum Mode { case encode, decode }
    private let converter: AudioConverterRef, mode: Mode

    public init(_ mode: Mode) throws {
        var pcm = AudioStreamBasicDescription(
            mSampleRate: Double(OpusPacket.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagsNativeFloatPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var opus = AudioStreamBasicDescription()
        opus.mSampleRate = Double(OpusPacket.rate)
        opus.mFormatID = kAudioFormatOpus
        opus.mChannelsPerFrame = 2
        opus.mFramesPerPacket = UInt32(OpusPacket.frames)
        var value: AudioConverterRef?
        let status = mode == .encode ? AudioConverterNew(&pcm, &opus, &value) : AudioConverterNew(&opus, &pcm, &value)
        guard status == noErr, let value else { throw Fault.unsupported }
        converter = value
        self.mode = mode
        var prime = UInt32(kConverterPrimeMethod_None)
        AudioConverterSetProperty(value, kAudioConverterPrimeMethod, 4, &prime)
        if mode == .encode {
            var rate: UInt32 = 96_000
            AudioConverterSetProperty(value, kAudioConverterEncodeBitRate, 4, &rate)
        }
    }
    deinit { AudioConverterDispose(converter) }
    public func reset() { AudioConverterReset(converter) }

    public func encode(_ block: StereoBlock, sequence: UInt64) throws -> OpusPacket {
        guard mode == .encode else { throw Fault.state }
        var storage = Data(count: OpusPacket.maximumBytes)
        let length = try block.interleaved.withUnsafeBytes { source in
            try storage.withUnsafeMutableBytes { dest -> Int in
                var input = ConverterFeed(
                    bytes: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                    packets: UInt32(OpusPacket.frames), stride: 8, description: nil)
                var output = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: UInt32(dest.count), mData: dest.baseAddress))
                var count: UInt32 = 1
                var packet = AudioStreamPacketDescription()
                let status = AudioConverterFillComplexBuffer(converter, feed, &input, &count, &output, &packet)
                guard status == noErr, input.packets == 0, count == 1, packet.mStartOffset == 0,
                    packet.mDataByteSize > 0, packet.mDataByteSize <= dest.count
                else { throw Fault.hardware }
                return Int(packet.mDataByteSize)
            }
        }
        storage.count = length
        return try OpusPacket(sequence: sequence, timestamp: block.timestamp, data: storage)
    }

    public func decode(_ packet: OpusPacket) throws -> StereoBlock {
        guard mode == .decode else { throw Fault.state }
        var samples = [Float](repeating: 0, count: OpusPacket.frames * 2)
        var description = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: UInt32(OpusPacket.frames), mDataByteSize: UInt32(packet.data.count))
        try withUnsafeMutablePointer(to: &description) { desc in
            try packet.data.withUnsafeBytes { source in
                try samples.withUnsafeMutableBytes { dest in
                    var input = ConverterFeed(
                        bytes: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                        packets: 1, stride: source.count, description: desc)
                    var output = AudioBufferList(
                        mNumberBuffers: 1,
                        mBuffers: AudioBuffer(
                            mNumberChannels: 2, mDataByteSize: UInt32(dest.count), mData: dest.baseAddress))
                    var count = UInt32(OpusPacket.frames)
                    let status = AudioConverterFillComplexBuffer(converter, feed, &input, &count, &output, nil)
                    guard status == noErr || status == needsInput, input.packets == 0,
                        count > 0, count <= OpusPacket.frames,
                        output.mBuffers.mDataByteSize == Int(count) * 8
                    else { throw Fault.format }
                    // The native decoder can trim 120 priming samples at stream start.
                    // Pad at the front instead of waiting for another packet.
                    if count < OpusPacket.frames {
                        let missing = (OpusPacket.frames - Int(count)) * 8
                        memmove(dest.baseAddress! + missing, dest.baseAddress!, dest.count - missing)
                        memset(dest.baseAddress!, 0, missing)
                    }
                }
            }
        }
        return try StereoBlock(samples, timestamp: packet.timestamp)
    }
}
