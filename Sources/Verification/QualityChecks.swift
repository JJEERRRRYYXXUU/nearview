import CoreVideo
import Foundation
import MediaCore
import SharedProtocol

/// A generated bar pattern with analytically chosen luma and chroma perturbations.
/// The independent Python implementation checks only the resulting scalar metrics.
public enum QualityChecks {
    private static func bars(_ altered: Bool) throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, 960, 544, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pixel) == 0,
            let pixel, CVPixelBufferLockBaseAddress(pixel, []) == 0
        else { throw Fault.hardware }
        defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
        for plane in 0...1 {
            guard let address = CVPixelBufferGetBaseAddressOfPlane(pixel, plane) else { throw Fault.format }
            let bytes = address.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(pixel, plane) {
                for x in 0..<960 {
                    let bar = (x / 5 + y / 11) % 2 == 0
                    let value = plane == 0 ? (bar ? 44 : 207) : (x % 2 == 0 ? 82 : 197)
                    let delta = plane == 0 ? ((x + y) % 5 - 2) : (x % 2 == 0 ? -4 : 7)
                    bytes[y * stride + x] = UInt8(value + (altered ? delta : 0))
                }
            }
        }
        return pixel
    }
    public static func test() throws -> Fidelity {
        let original = try bars(false)
        let changed = try bars(true)
        let exact = try Fidelity(source: original, decoded: original)
        try require(exact.edgeMAE == 0 && abs(exact.ssim - 1) < 1e-9, "identical samples")
        let metrics = try Fidelity(source: original, decoded: changed)
        try require(
            metrics.psnrDB > 45 && metrics.psnrDB < 45.2 && metrics.ssim < 1 && metrics.edgeMAE > 3, "synthetic quality"
        )
        return metrics
    }
}
