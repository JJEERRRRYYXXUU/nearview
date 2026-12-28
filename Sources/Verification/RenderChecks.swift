import ClientCore
import CoreVideo
import Foundation
import MediaCore
import Metal
import SharedProtocol

public enum RenderChecks {
    /// Isolated clock fixture. No generated timestamp is included in a renderer trace.
    private static func checkPresentationTail() throws {
        let clock = try Trace()
        let t = clock.origin
        clock.mark(.f9, 1, at: t + 1_000_000)
        try require(clock.tailAfterPresentationNS == nil, "missing presentation must remain unknown")
        clock.mark(.f11, 1, at: t + 8_000_000)
        try require(clock.tailAfterPresentationNS == 0, "completed presentation tail")
        clock.mark(.f9, 2, at: t + 108_000_000)
        try require(clock.tailAfterPresentationNS == 100_000_000, "trailing freeze threshold")
        clock.mark(.f11, 2, at: t + 110_000_000)
        clock.mark(.f11, 1, at: t + 8_000_000)
        clock.mark(.f9, 3, at: t + 125_000_000)
        clock.mark(.f9, 1, at: t + 1_000_000)
        try require(clock.tailAfterPresentationNS == 15_000_000, "out-of-order callback tolerance")
    }
    public static func run() throws {
        try checkPresentationTail()
        let gpu = try MetalRenderer()
        let target = try gpu.target(width: 1920, height: 1080)
        let trace = try Trace()
        for full in [false, true] {
            let spec = try VideoSpec(fullRange: full)
            let source = try SyntheticFrameSource(spec)
            let buffer = FrameMailbox()
            let kicks = Locked(0)
            buffer.bind { kicks.withLock { $0 += 1 } }
            for id in 1...50 { buffer.submit(try source.frame(id: UInt64(id))) }
            guard let newest = buffer.pop() else { throw Fault.missing }
            try require(
                newest.id == 50 && buffer.dropped == 49 && kicks.snapshot == 1 && buffer.pop() == nil,
                "latest presentation")
            let ok = try gpu.draw(newest, to: target, trace: trace, wait: true)
            try require(ok, "metal draw")
            for (i, patch) in SyntheticFrameSource.patches.enumerated() {
                var bgra = [UInt8](repeating: 0, count: 4)
                target.getBytes(&bgra, bytesPerRow: 4, from: MTLRegionMake2D(80 + 110 * i, 112, 1, 1), mipmapLevel: 0)
                let y = (Double(patch.0) - (full ? 0 : 16)) / (full ? 255 : 219)
                let u = (Double(patch.1) - 128) / (full ? 255 : 224)
                let v = (Double(patch.2) - 128) / (full ? 255 : 224)
                let expected = [y + 1.8556 * u, y - 0.187324 * u - 0.468124 * v, y + 1.5748 * v, 1]
                for j in 0...3 {
                    let expectedByte = min(255, max(0, Int((expected[j] * 255).rounded())))
                    try require(abs(Int(bgra[j]) - expectedByte) <= 2, "BT.709 Metal patch \(i) component \(j)")
                }
            }
            let control = SampleRenderer()
            let ready = try control.enqueue(newest, trace: trace)
            try require(ready, "AVFoundation enqueue")
            control.clear()
        }
        try require(trace.total(.f10) == 4 && trace.total(.f11) == 0, "offscreen timing honesty")
        print("Metal 12/12 BT.709 patches within 2 RGB levels; 2 AVFoundation enqueues; latest-frame bounds passed")
    }
}
