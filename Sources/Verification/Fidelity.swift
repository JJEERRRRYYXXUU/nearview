import CoreVideo
import Foundation
import MediaCore
import SharedProtocol

/// Receives only lab-generated samples. No image or text data leaves the process.
public struct Fidelity: Codable {
    public let psnrDB: Double, ssim: Double, edgeMAE: Double
    public let patchMax: Int
    static func verifiedEvent(_ frame: RawFrame) throws -> UInt64? {
        let ids = try readIDs(frame.pixel)
        guard ids.frame == frame.id, ids.bright == (ids.event % 2 == 1) else { throw Fault.validation }
        return ids.event == 0 ? nil : ids.event
    }
    public static func readIDs(_ out: CVPixelBuffer) throws -> (
        frame: UInt64, event: UInt64, bright: Bool, patchMax: Int
    ) {
        guard CVPixelBufferGetPlaneCount(out) == 2, CVPixelBufferGetWidth(out) >= 960,
            CVPixelBufferGetHeight(out) >= 540
        else { throw Fault.format }
        try check(CVPixelBufferLockBaseAddress(out, .readOnly))
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let y = SyntheticFrameSource.plane(out, 0)
        let c = SyntheticFrameSource.plane(out, 1)
        let ys = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        let cs = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        func code(_ row: Int) -> UInt64 {
            var value: UInt64 = 0
            for i in 0..<64 where y[row * ys + 39 + i * 14] > 125 { value |= 1 << i }
            return value
        }
        var patch = 0
        for (i, ref) in SyntheticFrameSource.patches.enumerated() {
            let x = 80 + i * 110
            patch = max(
                patch, abs(Int(y[ys * 112 + x]) - Int(ref.0)), abs(Int(c[cs * 56 + x]) - Int(ref.1)),
                abs(Int(c[cs * 56 + x + 1]) - Int(ref.2)))
        }
        let bright = y[(CVPixelBufferGetHeight(out) / 2) * ys + CVPixelBufferGetWidth(out) / 2] > 125
        return (code(24), code(56), bright, patch)
    }
    public init(source: CVPixelBuffer, decoded: CVPixelBuffer) throws {
        patchMax = try Self.readIDs(decoded).patchMax
        let w = CVPixelBufferGetWidth(source)
        let h = CVPixelBufferGetHeight(source)
        guard w == CVPixelBufferGetWidth(decoded), h == CVPixelBufferGetHeight(decoded),
            CVPixelBufferGetPlaneCount(source) == 2,
            CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(decoded)
        else { throw Fault.format }
        try check(CVPixelBufferLockBaseAddress(source, .readOnly))
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        try check(CVPixelBufferLockBaseAddress(decoded, .readOnly))
        defer { CVPixelBufferUnlockBaseAddress(decoded, .readOnly) }
        let a = SyntheticFrameSource.plane(source, 0)
        let b = SyntheticFrameSource.plane(decoded, 0)
        let ac = SyntheticFrameSource.plane(source, 1)
        let bc = SyntheticFrameSource.plane(decoded, 1)
        let sa = CVPixelBufferGetBytesPerRowOfPlane(source, 0)
        let sb = CVPixelBufferGetBytesPerRowOfPlane(decoded, 0)
        let ca = CVPixelBufferGetBytesPerRowOfPlane(source, 1)
        let cb = CVPixelBufferGetBytesPerRowOfPlane(decoded, 1)
        var error = 0
        var edge = 0
        var n = 0
        var score = 0.0
        var blocks = 0
        for row in stride(from: 0, through: h - 8, by: 8) {
            for col in stride(from: 0, through: w - 8, by: 8) {
                var ax = 0
                var bx = 0
                var aa = 0
                var bb = 0
                var ab = 0
                for y in row..<row + 8 {
                    for x in col..<col + 8 {
                        let i = Int(a[y * sa + x])
                        let j = Int(b[y * sb + x])
                        ax += i
                        bx += j
                        aa += i * i
                        bb += j * j
                        ab += i * j
                        error += (i - j) * (i - j)
                        if y > 160, x > 0, abs(i - Int(a[y * sa + x - 1])) > 32 {
                            let p = y / 2 * ca + (x & ~1)
                            let q = y / 2 * cb + (x & ~1)
                            edge += abs(i - j) + abs(Int(ac[p]) - Int(bc[q])) + abs(Int(ac[p + 1]) - Int(bc[q + 1]))
                            n += 3
                        }
                    }
                }
                let u = Double(ax) / 64
                let v = Double(bx) / 64
                let contrast = 2 * (Double(ab) / 64 - u * v) + 58.5225
                let variance = Double(aa + bb) / 64 - u * u - v * v + 58.5225
                score += ((2 * u * v + 6.5025) * contrast) / ((u * u + v * v + 6.5025) * variance)
                blocks += 1
            }
        }
        psnrDB = 10 * log10(65025 * Double(blocks * 64) / Double(max(1, error)))
        ssim = score / Double(blocks)
        edgeMAE = Double(edge) / Double(max(1, n))
    }
}
