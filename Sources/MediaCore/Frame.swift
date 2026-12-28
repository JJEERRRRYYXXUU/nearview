import CoreMedia
import CoreVideo
import Foundation
import SharedProtocol

public struct RawFrame {
    public let id: UInt64
    public let pixel: CVPixelBuffer
    public let displayNS: UInt64
    public let eventID: UInt64?
    public init(id: UInt64, pixel: CVPixelBuffer, displayNS: UInt64 = Mono.ns, eventID: UInt64? = nil) {
        self.id = id
        self.pixel = pixel
        self.displayNS = displayNS
        self.eventID = eventID
    }
}
public protocol FrameSource: AnyObject {
    func start(deliver: @escaping (RawFrame) -> Void, failure: @escaping (Error) -> Void) async throws
    func stop() async
}
extension VideoSpec {
    public var pixelType: OSType {
        fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }
    public func tag(_ image: CVPixelBuffer) {
        CVBufferSetAttachment(
            image, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(
            image, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(
            image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }
    public func matches(_ image: CVPixelBuffer, allowBGRA: Bool = false) -> Bool {
        CVPixelBufferGetWidth(image) == width && CVPixelBufferGetHeight(image) == height
            && (CVPixelBufferGetPixelFormatType(image) == pixelType
                || (allowBGRA && CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA))
    }
}
public struct VTFailure: Error, CustomStringConvertible {
    public let code: OSStatus
    public var description: String { "VideoToolbox(\(code))" }
}
func check(_ code: OSStatus) throws {
    if code != noErr { throw VTFailure(code: code) }
}
