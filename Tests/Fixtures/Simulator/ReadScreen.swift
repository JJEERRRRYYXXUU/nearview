#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO

/// Mac-side, independent check of the Simulator's actual composited pixels.
/// Only used on the generated target. No external image packages are needed.
private struct Layout: Decodable {
    let frame: [Double], window: [Double], zoom: Double
}

@main enum ReadScreen {
    static func main() {
        do { try inspect() } catch {
            fputs("Simulator screenshot did not match the rendered source\n", stderr)
            exit(1)
        }
    }
    private enum Failure: Error { case image, format, color, marker }
    private static func inspect() throws {
        let args = CommandLine.arguments
        guard args.count == 3,
            let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: args[1]) as CFURL, nil),
            let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
            let color = CGColorSpace(name: CGColorSpace.sRGB)
        else { throw Failure.image }
        let data = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let layout = try JSONDecoder().decode(Layout.self, from: data)
        let w = image.width
        let h = image.height
        guard layout.frame.count == 4, layout.window.count == 2, min(w, h) >= 320,
            layout.window[0] > 0, layout.window[1] > 0,
            abs(Double(w) / layout.window[0] - Double(h) / layout.window[1]) < 0.01,
            let ctx = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: color, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue), let bytes = ctx.data
        else { throw Failure.format }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = bytes.assumingMemoryBound(to: UInt8.self)
        func rgb(_ u: Int, _ v: Int) -> [Int]? {
            let f = layout.frame
            let x = Int((f[0] + Double(u) / 1920 * f[2]) * Double(w) / layout.window[0])
            let y = Int((f[1] + Double(v) / 1080 * f[3]) * Double(h) / layout.window[1])
            guard (0..<w).contains(x), (0..<h).contains(y) else { return nil }
            let i = 4 * (y * w + x)
            return (0..<3).map { Int(pixels[i + $0]) }
        }
        let colors = [[0, 0, 0], [255, 255, 255], [255, 0, 0], [0, 255, 0], [0, 0, 255], [128, 128, 128]]
        var count = 0
        for (index, expected) in colors.enumerated() {
            guard let actual = rgb(80 + index * 110, 112) else { continue }
            guard zip(actual, expected).allSatisfy({ abs($0 - $1) < 32 }) else { throw Failure.color }
            count += 1
        }
        // The panned and magnified views clip the beginning of the strip.
        guard count >= (layout.zoom == 1 ? 6 : 2) else { throw Failure.color }
        var id: UInt64 = 0
        if layout.zoom == 1 {
            for bit in 0..<64 {
                guard let p = rgb(39 + bit * 14, 24) else { throw Failure.marker }
                if p.reduce(0, +) > 3 * 125 { id |= 1 << bit }
            }
            guard id > 0 else { throw Failure.marker }
        }
        print(id, count)
    }
}
#endif
