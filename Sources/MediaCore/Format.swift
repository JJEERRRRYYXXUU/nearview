import CoreMedia
import Foundation
import SharedProtocol
import VideoToolbox

extension VideoConfig {
    public init(spec: VideoSpec, format: CMFormatDescription) throws {
        let isHEVC = spec.preset.hevc
        guard CMFormatDescriptionGetMediaSubType(format) == (isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
        else { throw Fault.format }
        var sets = [Data]()
        for i in 0..<(isHEVC ? 3 : 2) {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            var count = 0
            var length: Int32 = 0
            if isHEVC {
                try check(
                    CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                        format, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &length))
            } else {
                try check(
                    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                        format, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                        parameterSetCountOut: &count, nalUnitHeaderLengthOut: &length))
            }
            guard length == 4, count == (isHEVC ? 3 : 2), let ptr, size <= 4096 else { throw Fault.format }
            sets.append(Data(bytes: ptr, count: size))
        }
        try self.init(spec: spec, parameterSets: sets)
    }
    public func makeFormat() throws -> CMVideoFormatDescription {
        let storage = parameterSets.map { $0 as NSData }
        var result: CMFormatDescription?
        try withExtendedLifetime(storage) {
            let pointers = storage.map { $0.bytes.assumingMemoryBound(to: UInt8.self) }
            let lengths = storage.map { $0.length }
            if spec.preset.hevc {
                try check(
                    CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: pointers,
                        parameterSetSizes: lengths, nalUnitHeaderLength: 4, extensions: nil,
                        formatDescriptionOut: &result))
            } else {
                try check(
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                        parameterSetSizes: lengths, nalUnitHeaderLength: 4, formatDescriptionOut: &result))
            }
        }
        guard let result else { throw Fault.format }
        let dim = CMVideoFormatDescriptionGetDimensions(result)
        guard dim.width == spec.width, dim.height == spec.height else { throw Fault.format }
        let extensions = CMFormatDescriptionGetExtensions(result) as NSDictionary? ?? [:]
        for (key, expected) in [
            (kCMFormatDescriptionExtension_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
            (kCMFormatDescriptionExtension_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCMFormatDescriptionExtension_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2),
        ] {
            if let actual = extensions[key] as? String, actual != expected as String { throw Fault.format }
        }
        let full = extensions[kCMFormatDescriptionExtension_FullRangeVideo] as? Bool ?? false
        guard full == spec.fullRange else { throw Fault.format }
        return result
    }
}

extension AccessUnit {
    func sample(format: CMVideoFormatDescription, fps: Int) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        var sample: CMSampleBuffer?
        try check(
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
                blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                flags: 0, blockBufferOut: &block))
        guard let block else { throw Fault.format }
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw Fault.bounds }
            try check(
                CMBlockBufferReplaceDataBytes(
                    with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count))
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: Int32(fps)),
            presentationTimeStamp: CMTime(value: Int64(id), timescale: Int32(fps)), decodeTimeStamp: .invalid)
        var length = bytes.count
        try check(
            CMSampleBufferCreateReady(
                allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                sampleSizeArray: &length, sampleBufferOut: &sample))
        guard let sample else { throw Fault.format }
        return sample
    }
}
